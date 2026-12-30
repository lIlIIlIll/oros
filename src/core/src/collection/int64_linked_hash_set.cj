package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64LinkedHashSetIterator <: Iterator<Int64> {
    private var token: ?PackedIteratorToken<Int64LinkedHashSet>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: PackedIteratorToken<Int64LinkedHashSet>) {
        this.token = Some(token)
    }

    public func next(): Option<Int64> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(set) => set
                case None =>
                    token = None
                    throw ConcurrentModificationException("Int64LinkedHashSet was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64LinkedHashSet was modified during iteration")
        }
        if (cursor >= owner.count) {
            done = true
            token = None
            return None
        }
        let value = owner.values[owner.order[cursor]]
        cursor++
        Some(value)
    }
}

/**
 * 按首次插入顺序保存唯一元素的有界哈希集合。查找预期为常数时间，插入预期摊销为常数时间，按位置读取为常数时间，删除最坏为线性时间。重复添加不改变位置。使用连续整数数组存储，不为各条目单独分配对象。
 *
 * 不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class Int64LinkedHashSet <: Iterable<Int64> {
    private let limit: Int64
    internal var values = Array<Int64>()
    // Maps live entryId -> slot index; freed entryIds chain through slotOfPos via freeHead.
    private var slotOfPos = Array<Int64>()
    internal var order = Array<Int64>()
    private var slots = Array<Int64>()
    private var threshold: Int64 = 0
    private var entryHigh: Int64 = 0
    private var freeHead: Int64 = -1
    internal var count: Int64 = 0
    private var activeToken: ?WeakRef<PackedIteratorToken<Int64LinkedHashSet>> = None
    private var hasIter: Bool = false

    /**
     * 创建空保序集合，不按上限预分配存储。
     *
     * @param maxSize 不同元素数上限，允许为零。
     * @throws IllegalArgumentException `maxSize` 为负数。
     */
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Int64LinkedHashSet maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /**
     * 以常数时间统计当前不同元素数。
     *
     * @return 已存不同元素数，不超过 `maxSize`。
     */
    public prop size: Int64 {
        get() { count }
    }

    @When[test]
    internal prop orderCapacityForTest: Int64 {
        get() { order.size }
    }

    /**
     * 以常数时间读取构造时设定的不同元素数上限。
     *
     * @return 允许同时保存的最大不同元素数，不随扩容而变化。
     */
    public prop maxSize: Int64 {
        get() { limit }
    }

    /**
     * 以常数时间判断集合是否为空。
     *
     * @return `size == 0`时为 `true`，否则为 `false`。
     */
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    /**
     * 按元素查找，不改变插入顺序。
     *
     * @param value 用于匹配的元素。
     * @return 存在相等的元素时为 `true`。
     */
    public func contains(value: Int64): Bool {
        findSlot(value) >= 0
    }

    /**
     * 在末尾加入尚不存在的元素。重复添加保留原元素和位置，即使已满也不报错或使迭代器失效。
     *
     * @param value 要加入集合的元素。
     * @return 实际新增时为 `true`，已存在时为 `false`。
     * @throws IllegalStateException 新增元素将超过 `maxSize`。
     */
    public func add(value: Int64): Bool {
        if (limit == 0) {
            throw IllegalStateException("Int64LinkedHashSet has maxSize 0")
        }
        if (count > 0 && findSlot(value) >= 0) {
            return false
        }
        if (count == limit) {
            throw IllegalStateException("Int64LinkedHashSet has reached maxSize (${limit})")
        }
        ensureSlotCapacity()
        let id = allocEntryId()
        let idx = int64FindEmptySlot(slots, value)
        values[id] = value
        slotOfPos[id] = idx
        slots[idx] = id + 1
        order[count] = id
        count++
        if (hasIter) {
            invalidateIterators()
        }
        true
    }

    /**
     * 删除匹配的元素并将后续条目前移。缺失时不影响迭代器；删除后重新插入排在末尾。
     *
     * @param value 用于匹配的元素。
     * @return 实际删除时为 `true`，未找到时为 `false`。
     */
    public func remove(value: Int64): Bool {
        if (count == 0) {
            return false
        }
        let slot = findSlot(value)
        if (slot < 0) {
            return false
        }
        let id = slots[slot] - 1
        int64BackwardShiftDelete(slots, values, slotOfPos, slot)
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
        true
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
     * 按当前插入顺序在常数时间内读取元素。
     *
     * @param index 零基位置，须满足 `0 <= index < size`。
     * @return 指定位置保存的元素。
     * @throws IndexOutOfBoundsException 位置为负或不小于当前元素数。
     */
    public func elementAt(index: Int64): Int64 {
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        values[order[index]]
    }

    /**
     * 复制全部元素，按插入顺序排列。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。
     */
    public func toArray(): Array<Int64> {
        if (count == 0) {
            return Array<Int64>()
        }
        let vs = values
        let ord = order
        Array<Int64>(count, { i => vs[ord[i]] })
    }

    /**
     * 借用当前容器遍历全部元素，按插入顺序排列。
     *
     * 新增元素、实际删除或清空非空集合会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     */
    public func iterator(): Iterator<Int64> {
        iteratorFor(None)
    }

    internal func iteratorFor(container: ?Object): Iterator<Int64> {
        let existing: Option<PackedIteratorToken<Int64LinkedHashSet>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PackedIteratorToken<Int64LinkedHashSet>(this, container)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        Int64LinkedHashSetIterator(token)
    }


    private func findSlot(value: Int64): Int64 {
        if (count == 0) {
            return -1
        }
        let mask = slots.size - 1
        var idx = mixInt64(value) & mask
        while (true) {
            let entry = slots[idx]
            if (entry == 0) {
                return -1
            }
            if (values[entry - 1] == value) {
                return idx
            }
            idx = (idx + 1) & mask
        }
        -1
    }

    private func allocEntryId(): Int64 {
        if (freeHead >= 0) {
            let reuse = freeHead
            freeHead = slotOfPos[reuse]
            return reuse
        }
        if (entryHigh == values.size) {
            let newCap = int64EntryCapacity(values.size, limit)
            let nextOrder = Array<Int64>(newCap, repeat: 0)
            let nextValues = Array<Int64>(newCap, repeat: 0)
            let nextSlotOfPos = Array<Int64>(newCap, repeat: 0)
            if (entryHigh > 0) {
                order.copyTo(nextOrder, 0, 0, count)
                values.copyTo(nextValues, 0, 0, entryHigh)
                slotOfPos.copyTo(nextSlotOfPos, 0, 0, entryHigh)
            }
            order = nextOrder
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
            slots = int64RehashOrdered(values, order, count, slotOfPos, newSlotsCap)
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
