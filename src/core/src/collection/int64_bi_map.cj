package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64BiMapIterator <: Iterator<(Int64, Int64)> {
    private var token: ?PackedIteratorToken<Int64BiMap>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: PackedIteratorToken<Int64BiMap>) {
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
                    throw ConcurrentModificationException("Int64BiMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64BiMap was modified during iteration")
        }
        if (cursor >= owner.count) {
            done = true
            token = None
            return None
        }
        let pair = (owner.keys[cursor], owner.values[cursor])
        cursor++
        Some(pair)
    }
}

/**
 * 键和值均唯一的有界双向映射。正向和反向查找对应同一绑定；值冲突时拒绝写入，不抢占已有绑定。遍历顺序未指定。使用两个整数索引，删除时用末项填补空位。
 *
 * 不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class Int64BiMap <: Iterable<(Int64, Int64)> {
    private let limit: Int64
    internal var keys = Array<Int64>()
    internal var values = Array<Int64>()
    private var fwdSlotOf = Array<Int64>()
    private var revSlotOf = Array<Int64>()
    private var fwdSlots = Array<Int64>()
    private var revSlots = Array<Int64>()
    private var threshold: Int64 = 0
    internal var count: Int64 = 0
    private var activeToken: ?WeakRef<PackedIteratorToken<Int64BiMap>> = None
    private var hasIter: Bool = false

    /**
     * 创建空双向映射，不按上限预分配存储。
     *
     * @param maxSize 绑定数上限，允许为零。
     * @throws IllegalArgumentException `maxSize` 为负数。
     */
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Int64BiMap maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /**
     * 以常数时间统计当前绑定数。
     *
     * @return 已存绑定数，不超过 `maxSize`。
     */
    public prop size: Int64 {
        get() { count }
    }

    /**
     * 以常数时间读取构造时设定的绑定数上限。
     *
     * @return 允许同时保存的最大绑定数，不随扩容而变化。
     */
    public prop maxSize: Int64 {
        get() { limit }
    }

    /**
     * 以常数时间判断双向映射是否为空。
     *
     * @return 没有任何绑定时为 `true`，否则为 `false`。
     */
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    /**
     * 按键检查正向绑定。
     *
     * @param key 用于查找绑定的键。
     * @return 该键已关联某个值时为 `true`。
     */
    public func containsKey(key: Int64): Bool {
        findFwdSlot(key) >= 0
    }

    /**
     * 按值检查反向绑定。
     *
     * @param value 用于反向查找的值。
     * @return 该值已关联某个键时为 `true`。
     */
    public func containsValue(value: Int64): Bool {
        findRevSlot(value) >= 0
    }

    /**
     * 查找与指定键绑定的值。
     *
     * @param key 用于查找绑定的键。
     * @return 找到时返回 `Some(值)`，缺失时返回 `None`。
     */
    public func get(key: Int64): Option<Int64> {
        let slot = findFwdSlot(key)
        if (slot < 0) { None } else { Some(values[fwdSlots[slot] - 1]) }
    }

    /**
     * 反向查找与指定值绑定的键。
     *
     * @param value 用于反向查找的值。
     * @return 找到时返回 `Some(键)`，缺失时返回 `None`。
     */
    public func getKey(value: Int64): Option<Int64> {
        let slot = findRevSlot(value)
        if (slot < 0) { None } else { Some(keys[revSlots[slot] - 1]) }
    }

    /**
     * 同时建立正反向绑定，或替换已有键的值。满表仍可改绑；重复写入同一绑定不使迭代器失效。冲突时两端均不变。
     *
     * @param key 要建立或更新绑定的键。
     * @param value 要绑定的值，不能已属于其他键。
     * @return 已有键返回 `Some(原值)`，新增绑定返回 `None`。
     * @throws IllegalStateException 值已绑定到其他键，或新增绑定将超过 `maxSize`。
     */
    public func put(key: Int64, value: Int64): Option<Int64> {
        if (limit == 0) {
            throw IllegalStateException("Int64BiMap has maxSize 0")
        }
        let keyHash = mixInt64(key)
        let valHash = mixInt64(value)
        var fIdx: Int64 = -1
        var rIdx: Int64 = -1
        if (count > 0) {
            let fRes = findSlotOrEmpty(fwdSlots, keys, key, keyHash)
            if (fRes >= 0) {
                return replaceExisting(fwdSlots[fRes] - 1, value, valHash)
            }
            fIdx = -(fRes + 1)
        }
        if (count == limit) {
            throw IllegalStateException("Int64BiMap has reached maxSize (${limit})")
        }
        if (count > 0) {
            let rRes = findSlotOrEmpty(revSlots, values, value, valHash)
            if (rRes >= 0) {
                throw IllegalStateException("Int64BiMap value is already bound to another key")
            }
            rIdx = -(rRes + 1)
        }
        if (ensureCapacityForInsert() || fIdx < 0 || rIdx < 0) {
            fIdx = findEmptyHashed(fwdSlots, keyHash)
            rIdx = findEmptyHashed(revSlots, valHash)
        }
        keys[count] = key
        values[count] = value
        fwdSlotOf[count] = fIdx
        revSlotOf[count] = rIdx
        fwdSlots[fIdx] = count + 1
        revSlots[rIdx] = count + 1
        count++
        if (hasIter) {
            invalidateIterators()
        }
        None
    }

    /**
     * 按键同时解除两个方向的绑定。缺失时不做修改。
     *
     * @param key 用于查找绑定的键。
     * @return 被解除的值；键不存在时返回 `None`。
     */
    public func removeKey(key: Int64): Option<Int64> {
        let fSlot = findFwdSlot(key)
        if (fSlot < 0) {
            return None
        }
        let pos = fwdSlots[fSlot] - 1
        let oldVal = values[pos]
        removeAtPos(pos)
        Some(oldVal)
    }

    /**
     * 按值同时解除两个方向的绑定。缺失时不做修改。
     *
     * @param value 用于反向查找的值。
     * @return 被解除的键；值不存在时返回 `None`。
     */
    public func removeValue(value: Int64): Option<Int64> {
        let rSlot = findRevSlot(value)
        if (rSlot < 0) {
            return None
        }
        let pos = revSlots[rSlot] - 1
        let oldKey = keys[pos]
        removeAtPos(pos)
        Some(oldKey)
    }

    /**
     * 一并清除正向和反向绑定。保留已分配容量。为空时不影响已有迭代器。
     */
    public func clear(): Unit {
        if (count == 0) {
            return
        }
        for (i in 0..count) {
            fwdSlots[fwdSlotOf[i]] = 0
            revSlots[revSlotOf[i]] = 0
        }
        count = 0
        if (hasIter) {
            invalidateIterators()
        }
    }

    /**
     * 复制全部键值对，顺序未指定。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。
     */
    public func toArray(): Array<(Int64, Int64)> {
        if (count == 0) {
            return Array<(Int64, Int64)>()
        }
        let ks = keys
        let vs = values
        Array<(Int64, Int64)>(count, { i => (ks[i], vs[i]) })
    }

    /**
     * 借用当前容器遍历全部键值对，顺序未指定。
     *
     * 新增、改绑、删除绑定或清空非空映射会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     */
    public func iterator(): Iterator<(Int64, Int64)> {
        iteratorFor(None)
    }

    internal func iteratorFor(container: ?Object): Iterator<(Int64, Int64)> {
        let existing: Option<PackedIteratorToken<Int64BiMap>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PackedIteratorToken<Int64BiMap>(this, container)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        Int64BiMapIterator(token)
    }

    private func replaceExisting(pos: Int64, value: Int64, valHash: Int64): Option<Int64> {
        let rRes = findSlotOrEmpty(revSlots, values, value, valHash)
        if (rRes >= 0) {
            if (revSlots[rRes] - 1 != pos) {
                throw IllegalStateException("Int64BiMap value is already bound to another key")
            }
            return Some(values[pos])
        }
        let oldVal = values[pos]
        int64BackwardShiftDelete(revSlots, values, revSlotOf, revSlotOf[pos])
        values[pos] = value
        // Backward-shift delete may shift probe chains, so re-find the empty slot with the cached hash.
        let newRSlot = findEmptyHashed(revSlots, valHash)
        revSlotOf[pos] = newRSlot
        revSlots[newRSlot] = pos + 1
        if (hasIter) {
            invalidateIterators()
        }
        Some(oldVal)
    }

    private func findSlotOrEmpty(slots: Array<Int64>, arr: Array<Int64>, target: Int64, hash: Int64): Int64 {
        let mask = slots.size - 1
        var idx = hash & mask
        while (true) {
            let entry = slots[idx]
            if (entry == 0) {
                return -(idx + 1)
            }
            if (arr[entry - 1] == target) {
                return idx
            }
            idx = (idx + 1) & mask
        }
        -1
    }

    private func findEmptyHashed(slots: Array<Int64>, hash: Int64): Int64 {
        let mask = slots.size - 1
        var idx = hash & mask
        while (slots[idx] != 0) {
            idx = (idx + 1) & mask
        }
        idx
    }

    private func removeAtPos(pos: Int64): Unit {
        int64BackwardShiftDelete(fwdSlots, keys, fwdSlotOf, fwdSlotOf[pos])
        int64BackwardShiftDelete(revSlots, values, revSlotOf, revSlotOf[pos])
        let last = count - 1
        if (pos != last) {
            let lastFwdSlot = fwdSlotOf[last]
            let lastRevSlot = revSlotOf[last]
            keys[pos] = keys[last]
            values[pos] = values[last]
            fwdSlotOf[pos] = lastFwdSlot
            revSlotOf[pos] = lastRevSlot
            fwdSlots[lastFwdSlot] = pos + 1
            revSlots[lastRevSlot] = pos + 1
        }
        count = last
        if (hasIter) {
            invalidateIterators()
        }
    }

    private func findFwdSlot(key: Int64): Int64 {
        if (count == 0) {
            return -1
        }
        let mask = fwdSlots.size - 1
        var idx = mixInt64(key) & mask
        while (true) {
            let entry = fwdSlots[idx]
            if (entry == 0) {
                return -1
            }
            if (keys[entry - 1] == key) {
                return idx
            }
            idx = (idx + 1) & mask
        }
        -1
    }

    private func findRevSlot(value: Int64): Int64 {
        if (count == 0) {
            return -1
        }
        let mask = revSlots.size - 1
        var idx = mixInt64(value) & mask
        while (true) {
            let entry = revSlots[idx]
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

    private func ensureCapacityForInsert(): Bool {
        if (count == keys.size) {
            let newCap = int64EntryCapacity(keys.size, limit)
            let nextKeys = Array<Int64>(newCap, repeat: 0)
            let nextValues = Array<Int64>(newCap, repeat: 0)
            let nextFwdOf = Array<Int64>(newCap, repeat: 0)
            let nextRevOf = Array<Int64>(newCap, repeat: 0)
            if (count > 0) {
                keys.copyTo(nextKeys, 0, 0, count)
                values.copyTo(nextValues, 0, 0, count)
                fwdSlotOf.copyTo(nextFwdOf, 0, 0, count)
                revSlotOf.copyTo(nextRevOf, 0, 0, count)
            }
            keys = nextKeys
            values = nextValues
            fwdSlotOf = nextFwdOf
            revSlotOf = nextRevOf
        }
        if (fwdSlots.size == 0) {
            let initCap = int64InitialHashCap(limit)
            let nextFwd = Array<Int64>(initCap, repeat: 0)
            let nextRev = Array<Int64>(initCap, repeat: 0)
            fwdSlots = nextFwd
            revSlots = nextRev
            threshold = int64GrowThreshold(initCap)
            return true
        }
        if (count >= threshold) {
            let newSlotsCap = int64NextSlotsCap(fwdSlots.size)
            let nextFwd = Array<Int64>(newSlotsCap, repeat: 0)
            let nextRev = Array<Int64>(newSlotsCap, repeat: 0)
            int64FillDense(keys, count, nextFwd, fwdSlotOf)
            int64FillDense(values, count, nextRev, revSlotOf)
            fwdSlots = nextFwd
            revSlots = nextRev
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
