package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class BmModToken<K, V> where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    var owner: ?BiMap<K, V>

    init(owner: BiMap<K, V>) {
        this.owner = Some(owner)
    }
}

private class BiMapIterator<K, V> <: Iterator<(K, V)> where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    private var token: ?BmModToken<K, V>
    private let specialized: ?Iterator<(K, V)>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(source: (Option<BmModToken<K, V>>, Option<Iterator<(K, V)>>)) {
        token = source[0]
        specialized = source[1]
    }

    @Frozen
    public func next(): Option<(K, V)> {
        if (let Some(it) <- specialized) { return it.next() }
        if (done) { return None }
        if (let Some(active) <- token && let Some(owner) <- active.owner) {
            if (owner.accessState < 0) {
                throw IllegalStateException("Cannot advance iterator during an active modification")
            }
            if (let GenericKeys(rows) <- owner.storage && cursor < rows[0].size) {
                let i = cursor
                if (let Some(key) <- rows[0].keys[i] && let Some(value) <- rows[1].keys[i]) {
                    cursor++
                    return Some((key, value))
                }
                throw IllegalStateException("Missing BiMap row")
            }
            finish(exhausted: true)
        } else {
            finish(exhausted: false)
        }
        None
    }

    private func finish(exhausted!: Bool): Unit {
        token = None
        done = exhausted
        if (!done) { throw ConcurrentModificationException("BiMap was modified during iteration") }
    }
}

private class BindingRows<K, V> <: Iterator<(String, String)>
    where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    private var token: ?BmModToken<K, V>
    private var row: Int64 = 0

    init(token: BmModToken<K, V>) { this.token = Some(token) }

    public func next(): Option<(String, String)> {
        if (let Some(active) <- token) {
            if (let Some(owner) <- active.owner) {
                let table = owner.stringTable()
                if (row == table.forward.size) {
                    token = None
                    return None
                }
                let pair = (table.forward.keys[row], table.reverse.keys[row])
                row++
                return Some(pair)
            }
            throw ConcurrentModificationException("BiMap was modified during iteration")
        }
        None
    }
}

/**
 * 键和值均唯一的有界双向映射。正向和反向查找对应同一绑定；值冲突时拒绝写入，不抢占已有绑定。遍历顺序未指定。
 *
 * 键和值的散列和相等关系须稳定，相等者散列相同。回调不应抛错，也不要依赖调用次数或顺序。回调失败时原错误向外传播，内容与已有迭代器保持不变。
 * 查询回调允许嵌套只读操作；修改回调只可读取常数时间属性。非法重入优先于参数和容量检查，抛出 `IllegalStateException`。
 *
 * 容器不克隆或关闭所存对象。不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class BiMap<K, V> <: Iterable<(K, V)>
    where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    private let limit: Int64
    internal var storage: KeyStorage<Int64BiMap, StringBindings, (KeyRows<K>, KeyRows<V>)>

    @Frozen
    private prop forward: KeyRows<K> {
        get() { storage.general[0] }
    }

    @Frozen
    private prop reverse: KeyRows<V> {
        get() { storage.general[1] }
    }

    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    internal var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<BmModToken<K, V>> = None

    /**
     * 创建空双向映射，不按上限预分配存储。
     *
     * @param maxSize 绑定数上限，允许为零。
     * @throws IllegalArgumentException `maxSize` 为负数。
     */
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("BiMap maxSize must not be negative")
        }
        this.limit = maxSize
        storage = if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            IntegerKeys(Int64BiMap(maxSize))
        } else if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            StringKeys(StringBindings(maxSize))
        } else {
            GenericKeys((KeyRows<K>(limit), KeyRows<V>(limit)))
        }
    }

    /**
     * 以常数时间统计当前绑定数。
     *
     * @return 已存绑定数，不超过 `maxSize`。
     */
    @Frozen
    public prop size: Int64 {
        get() {
            match (storage) {
                case IntegerKeys(table) => table.size
                case StringKeys(table) => table.forward.size
                case GenericKeys(pair) => pair[0].size
            }
        }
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
        get() { size == 0 }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /**
     * 按键检查正向绑定。
     *
     * @param key 用于查找绑定的键。
     * @return 该键已关联某个值时为 `true`。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func containsKey(key: K): Bool {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.containsKey(storageValue<K, Int64>(key))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return table.forward.find(storageValue<K, String>(key)) >= 0
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read BiMap during an active modification") }
        if (forward.size == 0) {
            return false
        }
        accessState++
        try {
            return forward.find(key, key.hashCode()) >= 0
        } finally {
            accessState--
        }
    }

    /**
     * 按值检查反向绑定。
     *
     * @param value 用于反向查找的值。
     * @return 该值已关联某个键时为 `true`。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func containsValue(value: V): Bool {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.containsValue(storageValue<V, Int64>(value))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return table.reverse.find(storageValue<V, String>(value)) >= 0
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read BiMap during an active modification") }
        if (forward.size == 0) {
            return false
        }
        accessState++
        try {
            return reverse.find(value, value.hashCode()) >= 0
        } finally {
            accessState--
        }
    }

    /**
     * 查找与指定键绑定的值。
     *
     * @param key 用于查找绑定的键。
     * @return 找到时返回 `Some(值)`，缺失时返回 `None`。已存的空选项表示为 `Some(None)`。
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
        if (accessState < 0) { throw IllegalStateException("Cannot read BiMap during an active modification") }
        if (forward.size == 0) {
            return None
        }
        accessState++
        try {
            let row = forward.find(key, key.hashCode())
            return if (row < 0) { None } else { reverse.keys[row] }
        } finally {
            accessState--
        }
    }

    /**
     * 反向查找与指定值绑定的键。
     *
     * @param value 用于反向查找的值。
     * @return 找到时返回 `Some(键)`，缺失时返回 `None`。键本身为空选项时返回 `Some(None)`。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    @Frozen
    public func getKey(value: V): Option<K> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<K>>(table.getKey(storageValue<V, Int64>(value)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return storageValue<Option<String>, Option<K>>(table.getKey(storageValue<V, String>(value)))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read BiMap during an active modification") }
        if (forward.size == 0) {
            return None
        }
        accessState++
        try {
            let row = reverse.find(value, value.hashCode())
            return if (row < 0) { None } else { forward.keys[row] }
        } finally {
            accessState--
        }
    }

    /**
     * 同时建立正反向绑定，或替换已有键的值。满表仍可改绑；重复写入同一绑定不使迭代器失效。改绑时保留原键对象。冲突时两端均不变。
     *
     * @param key 要建立或更新绑定的键。
     * @param value 要绑定的值，不能已属于其他键。
     * @return 已有键返回 `Some(原值)`，新增绑定返回 `None`。
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。值已绑定到其他键，或新增绑定将超过 `maxSize`。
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
            let text = storageValue<V, String>(value)
            let old = table.put(storageValue<K, String>(key), text)
            if (activeToken.isSome() && old != Some(text)) { invalidateIterators() }
            return storageValue<Option<String>, Option<V>>(old)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate BiMap during an active operation") }
        if (limit == 0) {
            throw IllegalStateException("BiMap has maxSize 0")
        }
        accessState = -1
        try {
            let keys = forward
            let values = reverse
            let kh = key.hashCode()
            let row = keys.find(key, kh)
            if (row < 0 && keys.size == limit) { throw IllegalStateException("BiMap has reached maxSize") }
            let vh = value.hashCode()
            let bound = values.find(value, vh)
            if (bound >= 0) {
                if (bound != row) { throw IllegalStateException("BiMap value is already bound to another key") }
                return values.keys[bound]
            }
            if (row >= 0) {
                let old = values.keys[row]
                values.replace(row, value, vh)
                invalidateIterators()
                return old
            }
            // Hash and compare both sides before reserving. Neither installation
            // allocates or calls user code, even if a prior attempt grew only one side.
            let forwardSlot = keys.insertionSlot(kh, row)
            let reverseSlot = values.insertionSlot(vh, bound)
            keys.append(key, kh, forwardSlot)
            values.append(value, vh, reverseSlot)
            invalidateIterators()
            return None
        } finally {
            accessState = 0
        }
    }

    /**
     * 按键同时解除两个方向的绑定。缺失时不做修改。
     *
     * @param key 用于查找绑定的键。
     * @return 被解除的值；键不存在时返回 `None`。
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。
     */
    @Frozen
    public func removeKey(key: K): Option<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<V>>(table.removeKey(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let row = table.forward.find(storageValue<K, String>(key))
            if (row < 0) { return None }
            let old = storageValue<String, V>(table.reverse.keys[row])
            table.remove(row)
            invalidateIterators()
            return Some(old)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate BiMap during an active operation") }
        if (forward.size == 0) {
            return None
        }
        accessState = -1
        try {
            let row = forward.find(key, key.hashCode())
            if (row < 0) { return None }
            let old = reverse.keys[row]
            removeRow(row)
            return old
        } finally {
            accessState = 0
        }
    }

    /**
     * 按值同时解除两个方向的绑定。缺失时不做修改。
     *
     * @param value 用于反向查找的值。
     * @return 被解除的键；值不存在时返回 `None`。
     * @throws IllegalStateException 在本容器的散列或相等比较回调中重入修改。
     */
    @Frozen
    public func removeValue(value: V): Option<K> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<K>>(table.removeValue(storageValue<V, Int64>(value)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let row = table.reverse.find(storageValue<V, String>(value))
            if (row < 0) { return None }
            let old = storageValue<String, K>(table.forward.keys[row])
            table.remove(row)
            invalidateIterators()
            return Some(old)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate BiMap during an active operation") }
        if (forward.size == 0) {
            return None
        }
        accessState = -1
        try {
            let row = reverse.find(value, value.hashCode())
            if (row < 0) { return None }
            let old = forward.keys[row]
            removeRow(row)
            return old
        } finally {
            accessState = 0
        }
    }

    /**
     * 一并清除正向和反向绑定。通用存储先准备两个新索引，准备失败则保留原绑定。为空时不影响已有迭代器。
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
            if (table.forward.size != 0) {
                storage = StringKeys(StringBindings(limit))
                invalidateIterators()
            }
            return
        }
        if (accessState != 0) { throw IllegalStateException("Cannot clear BiMap during an active operation") }
        if (forward.size == 0) {
            return
        }
        let freshForward = KeyRows<K>(limit)
        let freshReverse = KeyRows<V>(limit)
        storage = GenericKeys((freshForward, freshReverse))
        invalidateIterators()
    }

    /**
     * 复制全部键值对，顺序未指定。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。引用元素仍与容器共享对象。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    public func toArray(): Array<(K, V)> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<(Int64, Int64)>, Array<(K, V)>>(table.toArray())
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let pairs = Array<(String, String)>(table.forward.size, { i => (table.forward.keys[i], table.reverse.keys[i]) })
            return storageValue<Array<(String, String)>, Array<(K, V)>>(pairs)
        }
        if (accessState < 0) { throw IllegalStateException("Cannot snapshot BiMap during an active modification") }
        if (forward.size == 0) {
            return Array<(K, V)>()
        }
        let keys = forward
        let values = reverse
        Array<(K, V)>(keys.size, { i => (keys.at(i), values.at(i)) })
    }

    /**
     * 借用当前容器遍历全部键值对，顺序未指定。
     *
     * 新增、改绑、删除绑定或清空非空映射会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。修改回调中推进仍有效的迭代器会抛出 `IllegalStateException`。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     * @throws IllegalStateException 在本容器的修改回调中重入读取。
     */
    @Frozen
    public func iterator(): Iterator<(K, V)> {
        BiMapIterator<K, V>(iterationSource())
    }

    private func iterationSource(): (Option<BmModToken<K, V>>, Option<Iterator<(K, V)>>) {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return (None, Some(storageValue<Iterator<(Int64, Int64)>, Iterator<(K, V)>>(table.iteratorFor(Some(this)))))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot iterate BiMap during an active modification") }
        let existing: Option<BmModToken<K, V>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = BmModToken<K, V>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let rows = BindingRows<K, V>(token)
            return (None, Some(storageValue<Iterator<(String, String)>, Iterator<(K, V)>>(rows)))
        }
        (Some(token), None)
    }

    internal func stringTable(): StringBindings {
        match (storage) {
            case StringKeys(table) => table
            case _ => throw IllegalStateException("Expected string bindings")
        }
    }

    @Frozen
    private func removeRow(row: Int64): Unit {
        forward.remove(row)
        reverse.remove(row)
        invalidateIterators()
    }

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
