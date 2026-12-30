package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}

private class MmModToken<K, V> where K <: Hashable & Equatable<K> {
    var owner: ?MultiMap<K, V>

    init(owner: MultiMap<K, V>) {
        this.owner = Some(owner)
    }
}

private class MultiMapIterator<K, V> <: Iterator<(K, V)> where K <: Hashable & Equatable<K> {
    private var token: ?MmModToken<K, V>
    private var keyIndex: Int64
    private var valueIndex: Int64 = 0
    private var done: Bool = false

    init(token: MmModToken<K, V>, start: Int64) {
        this.token = Some(token)
        keyIndex = start
    }

    public func next(): Option<(K, V)> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(map) => map
                case None =>
                    token = None
                    throw ConcurrentModificationException("MultiMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("MultiMap was modified during iteration")
        }
        owner.checkReadable("Cannot advance iterator during an active modification")
        if (keyIndex < 0 || keyIndex >= owner.keyCount) {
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
 * 按键分组的有界多值映射。键组按首次插入顺序排列，组内按追加顺序保存值，允许重复。空组立即删除，再次插入该键时排在末尾。
 *
 * 键的散列和相等关系须稳定，相等者散列相同。回调不应抛错，也不要依赖调用次数或顺序。回调失败时原错误向外传播，内容与已有迭代器保持不变。
 * 查询回调允许嵌套只读操作；修改回调只可读取常数时间属性。非法重入优先于参数和容量检查，抛出 `IllegalStateException`。
 *
 * 容器不克隆或关闭所存对象。不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class MultiMap<K, V> <: Iterable<(K, V)> where K <: Hashable & Equatable<K> {
    private let limit: Int64
    private var storage: KeyStorage<Int64MultiMap, StringGroups, ValueGroups<K, V>>

    @Frozen
    private prop groups: ValueGroups<K, V> {
        get() { storage.general }
    }

    private var totalEntries: Int64 = 0
    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    private var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<MmModToken<K, V>> = None
    private var hasIter: Bool = false

    /**
     * 创建空多值映射，不按上限预分配存储。
     *
     * @param maxEntries 全部键组的键值对总数上限，允许为零。
     * @throws IllegalArgumentException `maxEntries` 为负数。
     */
    public init(maxEntries: Int64) {
        if (maxEntries < 0) {
            throw IllegalArgumentException("MultiMap maxEntries must not be negative")
        }
        this.limit = maxEntries
        storage = if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            IntegerKeys(Int64MultiMap(maxEntries))
        } else if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            StringKeys(StringGroups(maxEntries))
        } else {
            GenericKeys(ValueGroups<K, V>(maxEntries))
        }
    }

    /**
     * 以常数时间统计所有组中的条目。
     *
     * @return 已存键值对总数，同一键下的重复值分别计数。
     */
    @Frozen
    public prop size: Int64 {
        get() { if (let IntegerKeys(table) <- storage) { table.size } else { totalEntries } }
    }

    /**
     * 以常数时间统计非空键组。
     *
     * @return 至少关联一个值的不同键数。
     */
    @Frozen
    public prop keyCount: Int64 {
        get() {
            match (storage) {
                case IntegerKeys(table) => table.keyCount
                case StringKeys(table) => table.index.size
                case GenericKeys(table) => table.size
            }
        }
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
        get() { size == 0 }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /**
     * 检查指定键是否还有关联值。
     *
     * @param key 用于查找值组的键。
     * @return 该键至少关联一个值时为 `true`。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func containsKey(key: K): Bool {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.containsKey(storageValue<K, Int64>(key))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return table.index.find(storageValue<K, String>(key)) >= 0
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read MultiMap during an active modification") }
        if (totalEntries == 0) {
            return false
        }
        accessState++
        try {
            return groups.rows.find(key, key.hashCode()) >= 0
        } finally {
            accessState--
        }
    }

    /**
     * 统计指定键下的值，重复项分别计数。
     *
     * @param key 用于查找值组的键。
     * @return 该组的条目数；键不存在时为零。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func valueCount(key: K): Int64 {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.valueCount(storageValue<K, Int64>(key))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return table.count(storageValue<K, String>(key))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read MultiMap during an active modification") }
        if (totalEntries == 0) {
            return 0
        }
        accessState++
        try {
            let table = groups
            let row = table.lookup(key)
            return if (row < 0) { 0 } else { table.lengths[row] }
        } finally {
            accessState--
        }
    }

    /**
     * 按追加顺序复制指定组的所有值，保留重复项。
     *
     * @param key 用于查找值组的键。
     * @return 独立数组，键不存在时为空数组。不深复制值对象。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    @Frozen
    public func get(key: K): Array<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<Int64>, Array<V>>(table.get(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return storageValue<Array<String>, Array<V>>(table.get(storageValue<K, String>(key)))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read MultiMap during an active modification") }
        if (totalEntries == 0) {
            return Array<V>()
        }
        accessState++
        try {
            let table = groups
            let row = table.lookup(key)
            if (row < 0) { return Array<V>() }
            return table.snapshot(row)
        } finally {
            accessState--
        }
    }

    /**
     * 将一个值追加到键组末尾，新键在所有现有组之后建立新组。满表时即使键已存在也不再追加。
     *
     * @param key 接收新值的键。
     * @param value 要追加的值，可以与已有值相同。
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。键值对总数已达 `maxEntries`。
     */
    @Frozen
    public func add(key: K, value: V): Unit {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.add(storageValue<K, Int64>(key), storageValue<V, Int64>(value))
        }
        if (accessState != 0 || totalEntries == limit) { rejectAdd() }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let text = storageValue<K, String>(key)
            let item = storageValue<V, String>(value)
            if (!table.appendNext<Unit>(text, item, ())) { table.appendByKey(text, item) }
            totalEntries++
            if (hasIter) { invalidateIterators() }
            return
        }
        accessState = -1
        try {
            groups.append(key, value)
            totalEntries++
            if (hasIter) { invalidateIterators() }
        } finally {
            accessState = 0
        }
    }

    private func rejectAdd(): Nothing {
        checkIdle("Cannot mutate MultiMap during an active operation")
        throw IllegalStateException("MultiMap has reached maxEntries (${limit})")
    }

    /**
     * 删除指定键下最早追加的一个值。删除最后一个值时同时删除该键组。
     *
     * @param key 用于查找值组的键。
     * @return 被移除的值；键不存在时返回 `None` 且不修改映射。已存的空选项返回 `Some(None)`。
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。
     */
    @Frozen
    public func removeFirst(key: K): Option<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<V>>(table.removeFirst(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let first = table.removeFirst(storageValue<K, String>(key))
            if (first.isSome()) {
                totalEntries--
                invalidateIterators()
            }
            return storageValue<Option<String>, Option<V>>(first)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate MultiMap during an active operation") }
        if (totalEntries == 0) {
            return None
        }
        accessState = -1
        try {
            let table = groups
            let row = table.rows.find(key, key.hashCode())
            if (row < 0) { return None }
            let value = table.removeFirst(row)
            totalEntries--
            if (hasIter) { invalidateIterators() }
            return Some(value)
        } finally {
            accessState = 0
        }
    }

    /**
     * 移除整个键组，并按原追加顺序返回其值。
     *
     * @param key 用于查找值组的键。
     * @return 包含重复值的独立数组；缺失时返回空数组且不修改映射。数组内的对象不作深复制。
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。
     */
    @Frozen
    public func removeAll(key: K): Array<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<Int64>, Array<V>>(table.removeAll(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let removed = table.removeAll(storageValue<K, String>(key))
            if (removed.size != 0) {
                totalEntries -= removed.size
                invalidateIterators()
            }
            return storageValue<Array<String>, Array<V>>(removed)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate MultiMap during an active operation") }
        if (totalEntries == 0) {
            return Array<V>()
        }
        accessState = -1
        try {
            let table = groups
            let row = table.rows.find(key, key.hashCode())
            if (row < 0) { return Array<V>() }
            let result = table.detach(row)
            totalEntries -= result.size
            if (hasIter) { invalidateIterators() }
            return result
        } finally {
            accessState = 0
        }
    }

    /**
     * 删除全部键组和关联值，使 `size` 和 `keyCount` 都归零。为空时不影响已有迭代器。
     *
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。
     */
    @Frozen
    public func clear(): Unit {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.clear()
        }
        if (accessState != 0) { throw IllegalStateException("Cannot clear MultiMap during an active operation") }
        if (totalEntries == 0) {
            return
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            storage = StringKeys(StringGroups(limit))
        } else {
            storage = GenericKeys(ValueGroups<K, V>(limit))
        }
        totalEntries = 0
        invalidateIterators()
    }

    /**
     * 按键组的首次插入顺序列出当前所有键。
     *
     * @return 每个键只出现一次的独立数组。引用键仍与映射共享对象。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func keys(): Array<K> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<Int64>, Array<K>>(table.keys())
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let keys = Array<String>(table.index.size, repeat: "")
            var row = table.head
            for (i in 0..keys.size) {
                keys[i] = table.keyOfRow(row)
                row = table.nextRow(row)
            }
            return storageValue<Array<String>, Array<K>>(keys)
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read MultiMap during an active modification") }
        groups.keys()
    }

    /**
     * 复制全部键值对，先按键组顺序，再按组内追加顺序排列，保留重复项。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。引用元素仍与容器共享对象。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func toArray(): Array<(K, V)> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<(Int64, Int64)>, Array<(K, V)>>(table.toArray())
        }
        if (accessState < 0) { throw IllegalStateException("Cannot snapshot MultiMap during an active modification") }
        if (totalEntries == 0) {
            return Array<(K, V)>()
        }
        let out = ArrayList<(K, V)>(totalEntries)
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            var row = table.head
            while (row >= 0) {
                let key = storageValue<String, K>(table.keyOfRow(row))
                for (v in table.bucketOfRow(row)) { out.add((key, storageValue<String, V>(v))) }
                row = table.nextRow(row)
            }
        } else {
            for (kIdx in 0..keyCount) {
                let key = groups.keyAt(kIdx)
                for (v in groups.valueAt(kIdx)) { out.add((key, v)) }
            }
        }
        out.toArray()
    }

    /**
     * 借用当前容器遍历全部键值对，先按键组顺序，再按组内追加顺序排列，保留重复项。
     *
     * 追加值、实际删除值或清空非空映射会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。修改回调中推进仍有效的迭代器会抛出 `IllegalStateException`。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func iterator(): Iterator<(K, V)> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Iterator<(Int64, Int64)>, Iterator<(K, V)>>(table.iteratorFor(Some(this)))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot iterate MultiMap during an active modification") }
        let existing: Option<MmModToken<K, V>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = MmModToken<K, V>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        let start = if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            table.head
        } else { 0 }
        MultiMapIterator<K, V>(token, start)
    }

    internal func checkReadable(message: String): Unit {
        if (accessState < 0) {
            throw IllegalStateException(message)
        }
    }

    internal func stepAt(keyIndex: Int64, valueIndex: Int64): (K, V, Int64, Int64) {
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let key = storageValue<String, K>(table.keyOfRow(keyIndex))
            let bucket = table.bucketOfRow(keyIndex)
            let value = storageValue<String, V>(bucket[valueIndex])
            if (valueIndex + 1 < bucket.size) { return (key, value, keyIndex, valueIndex + 1) }
            return (key, value, table.nextRow(keyIndex), 0)
        }
        let key = groups.keyAt(keyIndex)
        let bucket = groups.valueAt(keyIndex)
        let value = bucket[valueIndex]
        let nextVal = valueIndex + 1
        if (nextVal < bucket.size) {
            (key, value, keyIndex, nextVal)
        } else {
            (key, value, keyIndex + 1, 0)
        }
    }

    private func checkIdle(message: String): Unit {
        if (accessState != 0) {
            throw IllegalStateException(message)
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
