package oros.collection

import std.collection.ConcurrentModificationException

internal func nextOrderCapacity(current: Int64, maxSize: Int64): Int64 {
    if (maxSize <= 0 || current >= maxSize) {
        return maxSize
    }
    if (current <= 0) {
        return if (maxSize < 4) { maxSize } else { 4 }
    }
    let half = current >> 1
    let growth = if (half > 0) { half } else { 1 }
    let headroom = maxSize - current
    if (growth > headroom) { maxSize } else { current + growth }
}

private class ModToken<K, V> where K <: Hashable & Equatable<K> {
    var owner: ?LinkedHashMap<K, V>

    init(owner: LinkedHashMap<K, V>) {
        this.owner = Some(owner)
    }
}

private class LinkedHashMapIterator<K, V> <: Iterator<(K, V)> where K <: Hashable & Equatable<K> {
    private var token: ?ModToken<K, V>
    private var cursor: Int64 = 0
    private var done: Bool = false
    private let specialized: ?Iterator<(K, V)>

    init(source: (Option<ModToken<K, V>>, Option<Iterator<(K, V)>>)) {
        token = source[0]
        specialized = source[1]
    }

    @Frozen
    public func next(): Option<(K, V)> {
        if (let Some(it) <- specialized) { return it.next() }
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(map) => map
                case None =>
                    token = None
                    throw ConcurrentModificationException("LinkedHashMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("LinkedHashMap was modified during iteration")
        }
        if (owner.accessState < 0) {
            throw IllegalStateException("Cannot advance iterator during an active modification")
        }
        if (let GenericKeys(table) <- owner.storage && cursor < table.size) {
            let row = owner.order[cursor]
            let key = match (table.keys[row]) {
                case Some(found) => found
                case None => throw IllegalStateException("Missing ordered key")
            }
            let value = match (owner.rowValues[row]) {
                case Some(found) => found
                case None => throw IllegalStateException("Missing ordered value")
            }
            cursor++
            return Some((key, value))
        }
        done = true
        token = None
        None
    }
}

private class OrderedStringRows<K, V> <: Iterator<(String, String)> where K <: Hashable & Equatable<K> {
    private var token: ?ModToken<K, V>
    private var cursor: Int64 = 0

    init(token: ModToken<K, V>) { this.token = Some(token) }

    public func next(): Option<(String, String)> {
        if (let Some(active) <- token) {
            if (let Some(owner) <- active.owner) {
                let table = owner.stringTable()
                if (cursor == table.index.size) {
                    token = None
                    return None
                }
                let pair = table.pairAt(cursor)
                cursor++
                return Some(pair)
            }
            throw ConcurrentModificationException("LinkedHashMap was modified during iteration")
        }
        None
    }
}

/**
 * 按首次插入顺序保存唯一键的有界哈希映射。查找预期为常数时间，插入预期摊销为常数时间，按位置读取为常数时间，删除最坏为线性时间。不提供活动键值视图。
 *
 * 键的散列和相等关系须稳定，相等者散列相同。回调不应抛错，也不要依赖调用次数或顺序。回调失败时原错误向外传播，内容与已有迭代器保持不变。
 * 查询回调允许嵌套只读操作；修改回调只可读取常数时间属性。非法重入优先于参数和容量检查，抛出 `IllegalStateException`。
 *
 * 容器不克隆或关闭所存对象。不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class LinkedHashMap<K, V> <: Iterable<(K, V)> where K <: Hashable & Equatable<K> {
    private let limit: Int64
    internal var storage: KeyStorage<Int64LinkedHashMap, StringOrder, KeyRows<K>>

    @Frozen
    private prop index: KeyRows<K> {
        get() { storage.general }
    }

    internal var order = Array<Int64>()
    internal var rowValues = Array<Option<V>>()
    @Frozen
    private prop count: Int64 { get() { index.size } }
    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    internal var accessState: Int64 = 0
    private var activeToken: ?ModToken<K, V> = None

    /**
     * 创建空保序映射，不按上限预分配存储。
     *
     * @param maxSize 不同键数上限，允许为零。
     * @throws IllegalArgumentException `maxSize` 为负数。
     */
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("LinkedHashMap maxSize must not be negative")
        }
        this.limit = maxSize
        storage = if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            IntegerKeys(Int64LinkedHashMap(maxSize))
        } else if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            StringKeys(StringOrder(maxSize))
        } else {
            GenericKeys(KeyRows<K>(limit))
        }
    }

    /**
     * 以常数时间统计当前不同键数。
     *
     * @return 已存不同键数，不超过 `maxSize`。
     */
    @Frozen
    public prop size: Int64 {
        get() {
            match (storage) {
                case IntegerKeys(table) => table.size
                case StringKeys(table) => table.index.size
                case GenericKeys(_) => count
            }
        }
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
        get() { size == 0 }
    }

    @When[test]
    internal prop orderCapacityForTest: Int64 {
        get() {
            match (storage) {
                case IntegerKeys(table) => table.orderCapacityForTest
                case StringKeys(table) => table.capacity
                case GenericKeys(_) => order.size
            }
        }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /**
     * 按键查找，不改变插入顺序。空表不调用散列或比较回调。
     *
     * @param key 用于匹配的键。
     * @return 存在相等的键时为 `true`。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    @Frozen
    public func contains(key: K): Bool {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.contains(storageValue<K, Int64>(key))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return table.index.find(storageValue<K, String>(key)) >= 0
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (count == 0) {
            return false
        }
        accessState++
        try {
            return index.find(key, key.hashCode()) >= 0
        } finally {
            accessState--
        }
    }

    /**
     * 读取键对应的值，不调整位置。空表不调用键回调。
     *
     * @param key 用于匹配的键。
     * @return 键存在时返回 `Some(值)`，否则返回 `None`。当值本身为空选项时返回 `Some(None)`。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    @Frozen
    public func get(key: K): Option<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<V>>(table.get(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return storageValue<Option<String>, Option<V>>(table.get(storageValue<K, String>(key)))
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (count == 0) {
            return None
        }
        accessState++
        try {
            let row = index.find(key, key.hashCode())
            return if (row < 0) { None } else { rowValues[row] }
        } finally {
            accessState--
        }
    }

    /**
     * 将新键追加到末尾，或原位覆盖已有键的值。即使已满也允许覆盖，且即使新旧值相等也使迭代器失效。覆盖保留最初的键对象。上限为零时不调用键回调。扩容失败不改变内容、顺序与迭代资格。
     *
     * @param key 要新增或匹配的键。
     * @param value 与该键关联的新值。
     * @return 新增时返回 `None`，覆盖时返回 `Some(原值)`。
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。新增键将超过 `maxSize`。检测到键散列不稳定时也会抛出。
     */
    @Frozen
    public func put(key: K, value: V): Option<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            let old = table.put(storageValue<K, Int64>(key), storageValue<V, Int64>(value))
            return storageValue<Option<Int64>, Option<V>>(old)
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let old = table.put(storageValue<K, String>(key), storageValue<V, String>(value))
            invalidateIterators()
            return storageValue<Option<String>, Option<V>>(old)
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate LinkedHashMap during an active operation")
        }
        if (limit == 0) {
            throw IllegalStateException("LinkedHashMap has maxSize 0")
        }
        accessState = -1
        try {
            let table = index
            let hash = key.hashCode()
            let row = table.find(key, hash)
            if (row >= 0) {
                let old = rowValues[row]
                rowValues[row] = Some(value)
                invalidateIterators()
                return old
            }
            if (count == limit) { throw IllegalStateException("LinkedHashMap has reached maxSize") }
            if (count != 0 && hash != key.hashCode()) {
                throw IllegalStateException("Unstable key hash")
            }
            let slot = table.insertionSlot(hash, row)
            let used = table.size
            if (rowValues.size == used) { growValues(table.keys.size) }
            if (order.size == used) { order = growRowOrder(order, limit) }
            let id = table.appendOrdered(order, key, hash, slot)
            rowValues[id] = Some(value)
            invalidateIterators()
            return None
        } finally {
            accessState = 0
        }
    }

    /**
     * 删除匹配的键并将后续条目前移。不重新散列后续条目。缺失时不影响迭代器；删除后重新插入排在末尾。
     *
     * @param key 用于匹配的键。
     * @return 找到时返回 `Some(原值)`，否则返回 `None`。
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。
     */
    @Frozen
    public func remove(key: K): Option<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<V>>(table.remove(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let old = table.remove(storageValue<K, String>(key))
            if (old.isSome()) { invalidateIterators() }
            return storageValue<Option<String>, Option<V>>(old)
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate LinkedHashMap during an active operation")
        }
        if (count == 0) {
            return None
        }
        accessState = -1
        let row = try {
            index.find(key, key.hashCode())
        } finally {
            accessState = 0
        }
        if (row < 0) { return None }
        index.removeOrdered(order, row)
        let old = rowValues[row]
        rowValues[row] = None
        invalidateIterators()
        old
    }

    /**
     * 删除全部条目，保留顺序数组容量。通用存储先准备空索引，准备失败则保留原内容和迭代资格。为空时不影响已有迭代器。
     *
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。
     */
    @Frozen
    public func clear(): Unit {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.clear()
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            if (table.index.size != 0) {
                table.clear()
                invalidateIterators()
            }
            return
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot clear LinkedHashMap during an active operation")
        }
        if (count == 0) {
            return
        }
        // Replace the index before discarding rows.
        let freshIndex = KeyRows<K>(limit)
        commitClear(GenericKeys(freshIndex))
        invalidateIterators()
    }

    private func commitClear(
        fresh: KeyStorage<Int64LinkedHashMap, StringOrder, KeyRows<K>>
    ): Unit {
        rowValues = Array<Option<V>>()
        storage = fresh
    }

    /**
     * 按当前插入顺序在常数时间内读取键。
     *
     * @param index 零基位置，须满足 `0 <= index < size`。
     * @return 指定位置保存的键。
     * @throws IndexOutOfBoundsException 位置为负或不小于当前元素数。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func keyAt(index: Int64): K {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Int64, K>(table.keyAt(index))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return storageValue<String, K>(table.pairAt(index)[0])
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        indexKeyAt(index)
    }

    /**
     * 按当前插入顺序在常数时间内读取值。
     *
     * @param index 零基位置，须满足 `0 <= index < size`。
     * @return 指定位置保存的值。
     * @throws IndexOutOfBoundsException 位置为负或不小于当前元素数。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func valueAt(index: Int64): V {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Int64, V>(table.valueAt(index))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return storageValue<String, V>(table.pairAt(index)[1])
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        orderedValue(index)
    }

    /**
     * 按插入顺序复制全部键。
     *
     * @return 独立的键数组，改写数组不影响映射。不深复制键对象。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func keys(): Array<K> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<Int64>, Array<K>>(table.keys())
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return Array<K>(table.index.size, { i => storageValue<String, K>(table.pairAt(i)[0]) })
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        Array<K>(count, { i => indexKeyAt(i) })
    }

    /**
     * 复制全部键值对，按插入顺序排列。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。引用元素仍与容器共享对象。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    @Frozen
    public func toArray(): Array<(K, V)> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<(Int64, Int64)>, Array<(K, V)>>(table.toArray())
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let pairs = Array<(String, String)>(table.index.size, { i => table.pairAt(i) })
            return storageValue<Array<(String, String)>, Array<(K, V)>>(pairs)
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        Array<(K, V)>(count, { i =>
            (indexKeyAt(i), orderedValue(i))
        })
    }

    /**
     * 借用当前容器遍历全部键值对，按插入顺序排列。
     *
     * 新增或覆盖键值对、实际删除或清空非空映射会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。修改回调中推进仍有效的迭代器会抛出 `IllegalStateException`。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    @Frozen
    public func iterator(): Iterator<(K, V)> {
        LinkedHashMapIterator<K, V>(iterationSource())
    }

    private func iterationSource(): (Option<ModToken<K, V>>, Option<Iterator<(K, V)>>) {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return (None, Some(storageValue<Iterator<(Int64, Int64)>, Iterator<(K, V)>>(table.iteratorFor(Some(this)))))
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot iterate LinkedHashMap during an active modification")
        }
        let token = match (activeToken) {
            case Some(existing) => existing
            case None =>
                let created = ModToken<K, V>(this)
                activeToken = Some(created)
                created
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let rows = OrderedStringRows<K, V>(token)
            return (None, Some(storageValue<Iterator<(String, String)>, Iterator<(K, V)>>(rows)))
        }
        (Some(token), None)
    }

    internal func stringTable(): StringOrder {
        storage.strings
    }

    @Frozen
    private func indexKeyAt(i: Int64): K { index.at(order[i]) }

    @Frozen
    private func orderedValue(i: Int64): V {
        match (rowValues[order[i]]) {
            case Some(value) => value
            case None => throw IllegalStateException("Missing ordered value")
        }
    }

    private func growValues(capacity: Int64): Unit {
        let next = Array<Option<V>>(capacity, repeat: None)
        if (count > 0) { rowValues.copyTo(next, 0, 0, count) }
        rowValues = next
    }

    @Frozen
    private func invalidateIterators(): Unit {
        if (let Some(token) <- activeToken) {
            token.owner = None
            activeToken = None
        }
    }
}
