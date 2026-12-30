package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class LinkedSetModToken<T> where T <: Hashable & Equatable<T> {
    var owner: ?LinkedHashSet<T>

    init(owner: LinkedHashSet<T>) {
        this.owner = Some(owner)
    }
}

private class LinkedHashSetIterator<T> <: Iterator<T> where T <: Hashable & Equatable<T> {
    private var token: ?LinkedSetModToken<T>
    private var cursor: Int64 = 0
    private var done: Bool = false
    private let specialized: ?Iterator<T>

    init(source: (Option<LinkedSetModToken<T>>, Option<Iterator<T>>)) {
        token = source[0]
        specialized = source[1]
    }

    @Frozen
    public func next(): Option<T> {
        if (let Some(it) <- specialized) { return it.next() }
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(set) => set
                case None =>
                    token = None
                    throw ConcurrentModificationException("LinkedHashSet was modified during iteration")
            }
            case None => throw ConcurrentModificationException("LinkedHashSet was modified during iteration")
        }
        if (owner.accessState < 0) {
            throw IllegalStateException("Cannot advance iterator during an active modification")
        }
        if (let General(table) <- owner.storage && cursor < table.size) {
            let row = owner.order[cursor]
            let key = match (table.keys[row]) {
                case Some(found) => found
                case None => throw IllegalStateException("Missing ordered key")
            }
            cursor++
            return Some(key)
        }
        done = true
        token = None
        None
    }
}

/**
 * 按首次插入顺序保存唯一元素的有界哈希集合。查找预期为常数时间，插入预期摊销为常数时间，按位置读取为常数时间，删除最坏为线性时间。重复添加不改变位置。
 *
 * 元素的散列和相等关系须稳定，相等者散列相同。回调不应抛错，也不要依赖调用次数或顺序。回调失败时原错误向外传播，内容与已有迭代器保持不变。
 * 查询回调允许嵌套只读操作；修改回调只可读取常数时间属性。非法重入优先于参数和容量检查，抛出 `IllegalStateException`。
 *
 * 容器不克隆或关闭所存对象。不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class LinkedHashSet<T> <: Iterable<T> where T <: Hashable & Equatable<T> {
    private let limit: Int64
    internal var storage: ContainerStorage<Int64LinkedHashSet, KeyRows<T>>

    @Frozen
    private prop index: KeyRows<T> {
        get() { storage.general }
    }

    internal var order = Array<Int64>()
    @Frozen
    private prop count: Int64 { get() { index.size } }
    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    internal var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<LinkedSetModToken<T>> = None

    /**
     * 创建空保序集合，不按上限预分配存储。
     *
     * @param maxSize 不同元素数上限，允许为零。
     * @throws IllegalArgumentException `maxSize` 为负数。
     */
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("LinkedHashSet maxSize must not be negative")
        }
        this.limit = maxSize
        storage = if (Array<T>() is Array<Int64>) {
            Packed(Int64LinkedHashSet(maxSize))
        } else {
            General(KeyRows<T>(limit))
        }
    }

    /**
     * 以常数时间统计当前不同元素数。
     *
     * @return 已存不同元素数，不超过 `maxSize`。
     */
    @Frozen
    public prop size: Int64 {
        get() { if (let Packed(table) <- storage) { table.size } else { count } }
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
        get() { if (let Packed(table) <- storage) { table.isEmpty } else { count == 0 } }
    }

    @When[test]
    internal prop orderCapacityForTest: Int64 {
        get() { if (let Packed(table) <- storage) { table.orderCapacityForTest } else { order.size } }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /**
     * 按元素查找，不改变插入顺序。空表不调用散列或比较回调。
     *
     * @param value 用于匹配的元素。
     * @return 存在相等的元素时为 `true`。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    @Frozen
    public func contains(value: T): Bool {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.contains(storageValue<T, Int64>(value))
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashSet during an active modification")
        }
        if (count == 0) {
            return false
        }
        accessState++
        try {
            return index.find(value, value.hashCode()) >= 0
        } finally {
            accessState--
        }
    }

    /**
     * 在末尾加入尚不存在的元素。重复添加保留原元素和位置，即使已满也不报错或使迭代器失效。
     *
     * @param value 要加入集合的元素。
     * @return 实际新增时为 `true`，已存在时为 `false`。
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。新增元素将超过 `maxSize`。检测到散列不稳定时也会抛出。
     */
    @Frozen
    public func add(value: T): Bool {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.add(storageValue<T, Int64>(value))
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate LinkedHashSet during an active operation")
        }
        if (limit == 0) {
            throw IllegalStateException("LinkedHashSet has maxSize 0")
        }
        accessState = -1
        try {
            let table = index
            let hash = value.hashCode()
            let row = table.find(value, hash)
            if (row >= 0) {
                return false
            }
            if (count == limit) { throw IllegalStateException("LinkedHashSet has reached maxSize") }
            if (count == order.size && count != 0 && hash != value.hashCode()) {
                throw IllegalStateException("Unstable key hash")
            }
            let slot = table.insertionSlot(hash, row)
            let used = table.size
            if (order.size == used) { order = growRowOrder(order, limit) }
            let _ = table.appendOrdered(order, value, hash, slot)
            invalidateIterators()
            return true
        } finally {
            accessState = 0
        }
    }

    /**
     * 删除匹配的元素并将后续条目前移。不重新散列后续条目。缺失时不影响迭代器；删除后重新插入排在末尾。
     *
     * @param value 用于匹配的元素。
     * @return 实际删除时为 `true`，未找到时为 `false`。
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。
     */
    @Frozen
    public func remove(value: T): Bool {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.remove(storageValue<T, Int64>(value))
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate LinkedHashSet during an active operation")
        }
        if (count == 0) {
            return false
        }
        accessState = -1
        let row = try {
            index.find(value, value.hashCode())
        } finally {
            accessState = 0
        }
        if (row < 0) { return false }
        index.removeOrdered(order, row)
        invalidateIterators()
        true
    }

    /**
     * 删除全部条目，保留顺序数组容量。通用存储先准备空索引，准备失败则保留原内容和迭代资格。为空时不影响已有迭代器。
     *
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。
     */
    @Frozen
    public func clear(): Unit {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.clear()
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot clear LinkedHashSet during an active operation")
        }
        if (count == 0) {
            return
        }
        let freshIndex = KeyRows<T>(limit)
        commitClear(General(freshIndex))
        invalidateIterators()
    }

    private func commitClear(fresh: ContainerStorage<Int64LinkedHashSet, KeyRows<T>>): Unit {
        storage = fresh
    }

    /**
     * 按当前插入顺序在常数时间内读取元素。
     *
     * @param index 零基位置，须满足 `0 <= index < size`。
     * @return 指定位置保存的元素。
     * @throws IndexOutOfBoundsException 位置为负或不小于当前元素数。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func elementAt(index: Int64): T {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Int64, T>(table.elementAt(index))
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashSet during an active modification")
        }
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        indexKeyAt(index)
    }

    /**
     * 复制全部元素，按插入顺序排列。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。引用元素仍与容器共享对象。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    @Frozen
    public func toArray(): Array<T> {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<Int64>, Array<T>>(table.toArray())
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashSet during an active modification")
        }
        Array<T>(count, { i => indexKeyAt(i) })
    }

    /**
     * 借用当前容器遍历全部元素，按插入顺序排列。
     *
     * 新增元素、实际删除或清空非空集合会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。修改回调中推进仍有效的迭代器会抛出 `IllegalStateException`。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    @Frozen
    public func iterator(): Iterator<T> {
        LinkedHashSetIterator<T>(iterationSource())
    }

    private func iterationSource(): (Option<LinkedSetModToken<T>>, Option<Iterator<T>>) {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return (None, Some(storageValue<Iterator<Int64>, Iterator<T>>(table.iteratorFor(Some(this)))))
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot iterate LinkedHashSet during an active modification")
        }
        let existing: Option<LinkedSetModToken<T>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = LinkedSetModToken<T>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        (Some(token), None)
    }

    @Frozen
    private func indexKeyAt(i: Int64): T { index.at(order[i]) }

    @Frozen
    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.owner = None
            }
            activeToken = None
        }
    }
}
