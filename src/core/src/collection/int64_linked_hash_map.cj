package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64LinkedHashMapIterator <: Iterator<(Int64, Int64)> {
    private var token: ?PackedIteratorToken<Int64LinkedHashMap>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: PackedIteratorToken<Int64LinkedHashMap>) {
        this.token = Some(token)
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
                    throw ConcurrentModificationException("Int64LinkedHashMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64LinkedHashMap was modified during iteration")
        }
        if (cursor >= owner.count) {
            done = true
            token = None
            return None
        }
        let id = owner.order[cursor]
        cursor++
        Some((owner.keysArr[id], owner.values[id]))
    }
}

/**
 * 按首次插入顺序保存唯一键的有界哈希映射。查找预期为常数时间，插入预期摊销为常数时间，按位置读取为常数时间，删除最坏为线性时间。不提供活动键值视图。使用连续整数数组存储，不为各条目单独分配对象。
 *
 * 不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class Int64LinkedHashMap <: Iterable<(Int64, Int64)> {
    private let limit: Int64
    internal var keysArr = Array<Int64>()
    internal var values = Array<Int64>()
    // Maps live entryId -> slot index; freed entryIds chain through slotOfPos via freeHead.
    private var slotOfPos = Array<Int64>()
    internal var order = Array<Int64>()
    private var slots = Array<Int64>()
    private var threshold: Int64 = 0
    private var entryHigh: Int64 = 0
    private var freeHead: Int64 = -1
    internal var count: Int64 = 0
    private var activeToken: ?WeakRef<PackedIteratorToken<Int64LinkedHashMap>> = None
    private var hasIter: Bool = false

    /**
     * 创建空保序映射，不按上限预分配存储。
     *
     * @param maxSize 不同键数上限，允许为零。
     * @throws IllegalArgumentException `maxSize` 为负数。
     */
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Int64LinkedHashMap maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /**
     * 以常数时间统计当前不同键数。
     *
     * @return 已存不同键数，不超过 `maxSize`。
     */
    public prop size: Int64 {
        get() { count }
    }

    @When[test]
    internal prop orderCapacityForTest: Int64 {
        get() { order.size }
    }

    /**
     * 以常数时间读取构造时设定的不同键数上限。
     *
     * @return 允许同时保存的最大不同键数，不随扩容而变化。
     */
    public prop maxSize: Int64 {
        get() { limit }
    }

    /**
     * 以常数时间判断映射是否为空。
     *
     * @return `size == 0`时为 `true`，否则为 `false`。
     */
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    /**
     * 按键查找，不改变插入顺序。
     *
     * @param key 用于匹配的键。
     * @return 存在相等的键时为 `true`。
     */
    public func contains(key: Int64): Bool {
        findSlot(key) >= 0
    }

    /**
     * 读取键对应的值，不调整位置。
     *
     * @param key 用于匹配的键。
     * @return 键存在时返回 `Some(值)`，否则返回 `None`。
     */
    public func get(key: Int64): Option<Int64> {
        let slot = findSlot(key)
        if (slot < 0) {
            return None
        }
        Some(values[slots[slot] - 1])
    }

    /**
     * 将新键追加到末尾，或原位覆盖已有键的值。即使已满也允许覆盖，且即使新旧值相等也使迭代器失效。扩容失败不改变内容、顺序与迭代资格。
     *
     * @param key 要新增或匹配的键。
     * @param value 与该键关联的新值。
     * @return 新增时返回 `None`，覆盖时返回 `Some(原值)`。
     * @throws IllegalStateException 新增键将超过 `maxSize`。
     */
    public func put(key: Int64, value: Int64): Option<Int64> {
        if (limit == 0) {
            throw IllegalStateException("Int64LinkedHashMap has maxSize 0")
        }
        if (count > 0) {
            let slot = findSlot(key)
            if (slot >= 0) {
                let id = slots[slot] - 1
                let previous = values[id]
                values[id] = value
                if (hasIter) {
                    invalidateIterators()
                }
                return Some(previous)
            }
        }
        if (count == limit) {
            throw IllegalStateException("Int64LinkedHashMap has reached maxSize (${limit})")
        }
        insertNew(key, value)
        None
    }

    /**
     * 删除匹配的键并将后续条目前移。缺失时不影响迭代器；删除后重新插入排在末尾。
     *
     * @param key 用于匹配的键。
     * @return 找到时返回 `Some(原值)`，否则返回 `None`。
     */
    public func remove(key: Int64): Option<Int64> {
        if (count == 0) {
            return None
        }
        let slot = findSlot(key)
        if (slot < 0) {
            return None
        }
        let id = slots[slot] - 1
        let previous = values[id]
        int64BackwardShiftDelete(slots, keysArr, slotOfPos, slot)
        slotOfPos[id] = freeHead
        freeHead = id
        let pos = int64FindInOrder(order, count, id)
        let newCount = count - 1
        if (newCount > pos) {
            order.copyTo(order, pos + 1, pos, newCount - pos)
        }
        count = newCount
        if (hasIter) {
            invalidateIterators()
        }
        Some(previous)
    }

    /**
     * 删除全部条目，保留顺序数组容量。为空时不影响已有迭代器。
     */
    public func clear(): Unit {
        if (count == 0) {
            return
        }
        for (i in 0..count) {
            slots[slotOfPos[order[i]]] = 0
        }
        count = 0
        entryHigh = 0
        freeHead = -1
        if (hasIter) {
            invalidateIterators()
        }
    }

    /**
     * 按当前插入顺序在常数时间内读取键。
     *
     * @param index 零基位置，须满足 `0 <= index < size`。
     * @return 指定位置保存的键。
     * @throws IndexOutOfBoundsException 位置为负或不小于当前元素数。
     */
    public func keyAt(index: Int64): Int64 {
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        keysArr[order[index]]
    }

    /**
     * 按当前插入顺序在常数时间内读取值。
     *
     * @param index 零基位置，须满足 `0 <= index < size`。
     * @return 指定位置保存的值。
     * @throws IndexOutOfBoundsException 位置为负或不小于当前元素数。
     */
    public func valueAt(index: Int64): Int64 {
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        values[order[index]]
    }

    /**
     * 按插入顺序复制全部键。
     *
     * @return 独立的键数组，改写数组不影响映射。
     */
    public func keys(): Array<Int64> {
        if (count == 0) {
            return Array<Int64>()
        }
        let ks = keysArr
        let ord = order
        Array<Int64>(count, { i => ks[ord[i]] })
    }

    /**
     * 复制全部键值对，按插入顺序排列。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。
     */
    public func toArray(): Array<(Int64, Int64)> {
        if (count == 0) {
            return Array<(Int64, Int64)>()
        }
        let ks = keysArr
        let vs = values
        let ord = order
        Array<(Int64, Int64)>(count, { i =>
            let id = ord[i]
            (ks[id], vs[id])
        })
    }

    /**
     * 借用当前容器遍历全部键值对，按插入顺序排列。
     *
     * 新增或覆盖键值对、实际删除或清空非空映射会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     */
    public func iterator(): Iterator<(Int64, Int64)> {
        iteratorFor(None)
    }

    internal func iteratorFor(container: ?Object): Iterator<(Int64, Int64)> {
        let existing: Option<PackedIteratorToken<Int64LinkedHashMap>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PackedIteratorToken<Int64LinkedHashMap>(this, container)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        Int64LinkedHashMapIterator(token)
    }


    private func findSlot(key: Int64): Int64 {
        if (count == 0) {
            return -1
        }
        let mask = slots.size - 1
        var idx = mixInt64(key) & mask
        while (true) {
            let entry = slots[idx]
            if (entry == 0) {
                return -1
            }
            if (keysArr[entry - 1] == key) {
                return idx
            }
            idx = (idx + 1) & mask
        }
        -1
    }

    private func insertNew(key: Int64, value: Int64): Unit {
        ensureSlotCapacity()
        let id = allocEntryId()
        let idx = int64FindEmptySlot(slots, key)
        keysArr[id] = key
        values[id] = value
        slotOfPos[id] = idx
        slots[idx] = id + 1
        order[count] = id
        count++
        if (hasIter) {
            invalidateIterators()
        }
    }

    private func allocEntryId(): Int64 {
        if (freeHead >= 0) {
            let reuse = freeHead
            freeHead = slotOfPos[reuse]
            return reuse
        }
        if (entryHigh == keysArr.size) {
            let newCap = int64EntryCapacity(keysArr.size, limit)
            let nextOrder = Array<Int64>(newCap, repeat: 0)
            let nextKeys = Array<Int64>(newCap, repeat: 0)
            let nextValues = Array<Int64>(newCap, repeat: 0)
            let nextSlotOfPos = Array<Int64>(newCap, repeat: 0)
            if (entryHigh > 0) {
                order.copyTo(nextOrder, 0, 0, count)
                keysArr.copyTo(nextKeys, 0, 0, entryHigh)
                values.copyTo(nextValues, 0, 0, entryHigh)
                slotOfPos.copyTo(nextSlotOfPos, 0, 0, entryHigh)
            }
            order = nextOrder
            keysArr = nextKeys
            values = nextValues
            slotOfPos = nextSlotOfPos
        }
        let fresh = entryHigh
        entryHigh++
        fresh
    }

    private func ensureSlotCapacity(): Unit {
        if (slots.size == 0) {
            let initCap = int64InitialHashCap(limit)
            slots = Array<Int64>(initCap, repeat: 0)
            threshold = int64GrowThreshold(initCap)
        } else if (count >= threshold) {
            let newSlotsCap = int64NextSlotsCap(slots.size)
            slots = int64RehashOrdered(keysArr, order, count, slotOfPos, newSlotsCap)
            threshold = int64GrowThreshold(newSlotsCap)
        }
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
