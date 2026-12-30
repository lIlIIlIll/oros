package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}

// Limit both insertion moves and prefix storage (8 KiB) by the declared capacity.
internal const OrderedQueueLimit: Int64 = 1024

private class PqModToken<T> {
    var owner: ?PriorityQueue<T>

    init(owner: PriorityQueue<T>) {
        this.owner = Some(owner)
    }
}

private class PriorityQueueIterator<T> <: Iterator<T> {
    private var token: ?PqModToken<T>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: PqModToken<T>) {
        this.token = Some(token)
    }

    public func next(): Option<T> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(pq) => pq
                case None =>
                    token = None
                    throw ConcurrentModificationException("PriorityQueue was modified during iteration")
            }
            case None => throw ConcurrentModificationException("PriorityQueue was modified during iteration")
        }
        owner.checkReadable("Cannot advance iterator during an active modification")
        if (cursor >= owner.size) {
            done = true
            token = None
            return None
        }
        let value = owner.readUnchecked(cursor)
        cursor++
        Some(value)
    }
}

/**
 * 有界优先队列，优先级相同时不保证出队先后。比较须给出一致的严格弱序，不能依赖比较次数和次序。比较期间只能读取本队列的常数时间属性；比较失败原样向外传播，内容、容量与迭代资格不变。
 *
 * 构造上限不超过 1024 且元素不是 `Int64` 时采用小型有序队列，但自然序 `String` 除外。其余队列使用二叉堆。选择取决于上限，不随当前元素数改变。
 *
 * 容器不克隆或关闭所存对象。不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class PriorityQueue<T> <: Iterable<T> {
    private let limit: Int64
    // A single typed slot avoids per-comparison boxing of generic callbacks on cjc 1.3.0-alpha.15.
    private let ordering: KeyStorage<Int64PriorityQueue, StringPriorityQueue, Array<(T, T) -> Int64>>
    // Small general queues move plain T slots, not Option<T> payloads.
    private var ordered: ?ArrayList<T> = None
    // Only reference-free integer slots may retain stale bits above count.
    private var plain = Array<T>()

    @Frozen
    private prop usesPackedOrder: Bool {
        get() {
            limit <= OrderedQueueLimit &&
                (Array<T>() is Array<Int32> || Array<T>() is Array<UInt32> || Array<T>() is Array<UInt64>)
        }
    }

    private var heap = Array<Option<T>>()
    private var intHeap = Array<Int64>()
    private var strHeap = Array<String>()
    private var prefixes = Array<UInt64>()
    private var count: Int64 = 0
    // 0 = idle, -1 = active comparator callback window.
    private var accessState: Int64 = 0
    private var hasIter: Bool = false
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<PqModToken<T>> = None

    /**
     * 创建采用指定比较器的空队列，不按上限预分配。
     *
     * @param maxSize 允许同时入队的元素数上限，可以为零。
     * @param compare 优先级比较函数。`compare(a, b) < 0` 表示 `a` 比 `b` 更早出队。
     * @throws IllegalArgumentException 元素数上限为负数。
     */
    @Frozen
    public init(maxSize: Int64, compare: (T, T) -> Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("PriorityQueue maxSize must not be negative")
        }
        this.limit = maxSize
        this.ordering = GenericKeys([compare])
        if (maxSize <= OrderedQueueLimit && !(Array<T>() is Array<Int64>) && !(Array<T>() is Array<String>) &&
            !usesPackedOrder) {
            ordered = Some(ArrayList<T>(0))
        }
    }

    internal init(natural: Int64PriorityQueue) {
        this.limit = natural.maxSize
        ordering = IntegerKeys(natural)
    }

    internal init(natural: StringPriorityQueue) {
        this.limit = natural.maxSize
        ordering = StringKeys(natural)
    }

    /**
     * 以常数时间统计当前元素数。
     *
     * @return 已存元素数，不超过 `maxSize`。
     */
    public prop size: Int64 {
        get() {
            if (let IntegerKeys(queue) <- ordering) {
                queue.size
            } else if (let StringKeys(sq) <- ordering) {
                sq.size
            } else {
                count
            }
        }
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
     * 以常数时间判断队列是否为空。
     *
     * @return 没有待出队元素时为 `true`，否则为 `false`。
     */
    public prop isEmpty: Bool {
        get() { size == 0 }
    }

    @When[test]
    internal prop heapCapacityForTest: Int64 {
        get() {
            if (let StringKeys(sq) <- ordering) {
                sq.capacityForTest
            } else if (Array<T>() is Array<Int64>) {
                intHeap.size
            } else if (Array<T>() is Array<String>) {
                strHeap.size
            } else if (usesPackedOrder) {
                plain.size
            } else if (let Some(list) <- ordered) {
                list.capacity
            } else {
                heap.size
            }
        }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /**
     * 在常数时间内查看最高优先级元素，不移除元素，不影响迭代器。
     *
     * @return 下一个将出队的元素；空队列返回 `None`。
     * @throws IllegalStateException 比较期间重入本队列。
     */
    public func peek(): Option<T> {
        if (let IntegerKeys(queue) <- ordering) {
            return storageValue<Option<Int64>, Option<T>>(queue.peek())
        }
        if (let StringKeys(sq) <- ordering) {
            return storageValue<Option<String>, Option<T>>(sq.peek())
        }
        checkReadable("Cannot read PriorityQueue during an active modification")
        if (count == 0) {
            return None
        }
        Some(readUnchecked(0))
    }

    /**
     * 加入一个元素，满队列不会淘汰现有元素。先完成扩容准备和比较，再提交插入。比较次数为 `O(log n)`，小型有序队列最坏需移动 `O(n)` 个槽位。
     *
     * @param value 要入队的元素，允许重复。
     * @throws IllegalStateException 比较期间重入本队列。元素数已达 `maxSize`。
     */
    @Frozen
    public func push(value: T): Unit {
        if (Array<T>() is Array<Int64> && let IntegerKeys(queue) <- ordering) {
            return queue.push(storageValue<T, Int64>(value))
        }
        if (Array<T>() is Array<String> && let StringKeys(sq) <- ordering) {
            sq.push(storageValue<T, String>(value))
            if (hasIter) { invalidateIterators() }
            return
        }
        checkIdle("Cannot mutate PriorityQueue during an active operation")
        if (count == limit) {
            throw IllegalStateException("PriorityQueue has reached maxSize (${limit})")
        }
        if (Array<T>() is Array<Int64>) {
            pushInt64Custom(value)
        } else if (Array<T>() is Array<String>) {
            let text = storageValue<T, String>(value)
            if (limit <= OrderedQueueLimit) {
                let callbacks = storageValue<Array<(T, T) -> Int64>, Array<(String, String) -> Int64>>(ordering.general)
                pushRanked(text, callbacks[0])
            } else {
                let slots = strHeap
                let needGrow = count == slots.size
                let prepared = if (needGrow) { growStrHeap() } else { slots }
                let hole = findSiftUpHole(value)
                if (needGrow) { strHeap = prepared }
                commitPush(prepared, hole, text)
            }
        } else if (let Some(list) <- ordered) {
            insertOrdered(list, value)
        } else {
            pushGeneral(value)
        }
        count++
        if (hasIter) { invalidateIterators() }
    }

    @Frozen
    private func pushGeneral(value: T): Unit {
        if (usesPackedOrder) {
            let old = plain
            let growing = count == old.size
            let dest = if (growing) {
                Array<T>(packedVectorCapacity(count, count + 1, limit), repeat: value)
            } else { old }
            let compare = ordering.general[0]
            accessState = -1
            let pos = try {
                sortedGap(old, count, value, compare)
            } finally {
                accessState = 0
            }
            if (growing && pos > 0) { old.copyTo(dest, 0, 0, pos) }
            if (pos < count) { old.copyTo(dest, pos, pos + 1, count - pos) }
            dest[pos] = value
            if (growing) { plain = dest }
            return
        }
        let slots = heap
        let growing = count == slots.size
        let prepared = if (growing) {
            Array<Option<T>>(packedVectorCapacity(count, count + 1, limit), repeat: None)
        } else { slots }
        let hole = findSiftUpHole(value)
        if (growing && count != 0) { slots.copyTo(prepared, 0, 0, count) }
        commitPush(prepared, hole, Some(value))
        if (growing) { heap = prepared }
    }

    private func pushRanked(value: String, compare: (String, String) -> Int64): Unit {
        let growing = count == strHeap.size
        let items = if (growing) { growStrHeap() } else { strHeap }
        let keys = if (growing) { Array<UInt64>(items.size, repeat: 0u64) } else { prefixes }
        if (growing && count > 0) { prefixes.copyTo(keys, 0, 0, count) }

        let rank = stringPrefix(value)
        let guess = prefixPosition(keys, count, rank)
        accessState = -1
        let pos = try {
            checkedPosition(items, count, guess, value, compare)
        } finally {
            accessState = 0
        }
        if (pos < count) {
            items.copyTo(items, pos, pos + 1, count - pos)
            keys.copyTo(keys, pos, pos + 1, count - pos)
        }
        items[pos] = value
        keys[pos] = rank
        if (growing) {
            strHeap = items
            prefixes = keys
        }
    }

    private func growIntHeap(): Array<Int64> {
        let next = Array<Int64>(nextOrderCapacity(intHeap.size, limit), repeat: 0)
        if (count > 0) {
            intHeap.copyTo(next, 0, 0, count)
        }
        next
    }

    private func growStrHeap(): Array<String> {
        let next = Array<String>(nextOrderCapacity(strHeap.size, limit), repeat: "")
        if (count > 0) {
            strHeap.copyTo(next, 0, 0, count)
        }
        next
    }

    @Frozen
    private func pushInt64Custom(value: T): Unit {
        let slots = intHeap
        let needGrow = count == slots.size
        let prepared = if (needGrow) { growIntHeap() } else { slots }
        let valInt = storageValue<T, Int64>(value)
        let hole = findSiftUpHole(value)
        if (needGrow) { intHeap = prepared }
        commitPush(prepared, hole, valInt)
    }

    @Frozen
    private func insertOrdered(list: ArrayList<T>, value: T): Unit {
        let growing = count == list.capacity
        let dest = if (growing) {
            let next = ArrayList<T>(packedVectorCapacity(count, count + 1, limit))
            if (count != 0) { next.add(all: list) }
            next
        } else { list }
        let comparator = ordering.general[0]
        accessState = -1
        let pos = try {
            // Only [0, count) is initialized. Comparator reentry cannot resize this
            // private list. The alias dies before dest.add can mutate its storage.
            let slots = unsafe { list.getRawArray() }
            sortedGap(slots, count, value, comparator)
        } finally {
            accessState = 0
        }
        dest.add(value, at: pos)
        if (growing) { ordered = Some(dest) }
    }

    // Both upward walks subtract one only from a positive child index.
    @Frozen
    @OverflowWrapping
    private func commitPush<S>(preparedHeap: Array<S>, hole: Int64, value: S): Unit {
        var pos = count
        while (pos > hole) {
            let parent = (pos - 1) >> 1
            preparedHeap[pos] = preparedHeap[parent]
            pos = parent
        }
        preparedHeap[hole] = value
    }

    /**
     * 移除并返回最高优先级元素。小型有序队列无需比较，耗时 `O(1)`；堆先确定调整路径再提交，耗时 `O(log n)`，至多两个元素时不比较。
     *
     * @return 出队的元素；队列为空时返回 `None` 且不使迭代器失效。
     * @throws IllegalStateException 比较期间重入本队列。
     */
    @Frozen
    public func pop(): Option<T> {
        if (Array<T>() is Array<Int64> && let IntegerKeys(queue) <- ordering) {
            return storageValue<Option<Int64>, Option<T>>(queue.pop())
        }
        if (Array<T>() is Array<String> && let StringKeys(sq) <- ordering) {
            let result = sq.pop()
            if (hasIter && result.isSome()) { invalidateIterators() }
            return storageValue<Option<String>, Option<T>>(result)
        }
        checkIdle("Cannot mutate PriorityQueue during an active operation")
        if (count == 0) {
            return None
        }
        if (Array<T>() is Array<String> && limit <= OrderedQueueLimit) {
            let last = count - 1
            let minimum = storageValue<String, T>(strHeap[last])
            strHeap[last] = ""
            prefixes[last] = 0u64
            count = last
            if (hasIter) { invalidateIterators() }
            return Some(minimum)
        }
        if (usesPackedOrder) {
            let last = count - 1
            let minimum = plain[last]
            count = last
            if (hasIter) { invalidateIterators() }
            return Some(minimum)
        }
        if (let Some(list) <- ordered) {
            let last = count - 1
            let minimum = list.remove(at: last)
            count = last
            if (hasIter) { invalidateIterators() }
            return Some(minimum)
        }
        popHeap()
    }

    @Frozen
    private func popHeap(): Option<T> {
        let top = itemAt(0, intHeap, strHeap)
        if (count == 1) {
            if (Array<T>() is Array<String>) {
                strHeap[0] = ""
            } else if (!(Array<T>() is Array<Int64>)) {
                heap[0] = None
            }
            count = 0
            if (hasIter) { invalidateIterators() }
            return Some(top)
        }
        let newCount = count - 1
        let last = itemAt(newCount, intHeap, strHeap)
        let (path, depth) = findSiftDownPath(last, newCount)
        if (Array<T>() is Array<Int64>) {
            commitPop(intHeap, path, depth, storageValue<T, Int64>(last))
        } else if (Array<T>() is Array<String>) {
            commitPop(strHeap, path, depth, storageValue<T, String>(last))
            strHeap[newCount] = ""
        } else {
            commitPop(heap, path, depth, Some(last))
            heap[newCount] = None
        }
        count = newCount
        if (hasIter) { invalidateIterators() }
        Some(top)
    }

    // Replay only the validated prefix: each child was below newCount during descent.
    @Frozen
    @OverflowWrapping
    private func commitPop<S>(slots: Array<S>, path: UInt64, depth: Int64, last: S): Unit {
        var bits = path
        var remaining = depth
        var pos: Int64 = 0
        while (remaining >= 2) {
            let child = (pos << 1) + 1 + Int64(bits & 1u64)
            let grandchild = (child << 1) + 1 + Int64((bits >> 1) & 1u64)
            slots[pos] = slots[child]
            slots[child] = slots[grandchild]
            pos = grandchild
            bits >>= 2
            remaining -= 2
        }
        if (remaining != 0) {
            let child = (pos << 1) + 1 + Int64(bits & 1u64)
            slots[pos] = slots[child]
            pos = child
        }
        slots[pos] = last
    }

    /**
     * 移除全部待出队元素，保留已分配容量。为空时不影响已有迭代器。
     *
     * @throws IllegalStateException 比较期间重入本队列。
     */
    public func clear(): Unit {
        if (let IntegerKeys(queue) <- ordering) {
            return queue.clear()
        }
        if (let StringKeys(sq) <- ordering) {
            if (sq.size > 0) {
                sq.clear()
                if (hasIter) { invalidateIterators() }
            }
            return
        }
        checkIdle("Cannot clear PriorityQueue during an active operation")
        if (count == 0) {
            return
        }
        if (Array<T>() is Array<String>) {
            for (i in 0..count) {
                strHeap[i] = ""
            }
            if (limit <= OrderedQueueLimit) {
                for (i in 0..count) { prefixes[i] = 0u64 }
            }
        } else if (let Some(list) <- ordered) {
            list.clear()
        } else if (!(Array<T>() is Array<Int64>) && !usesPackedOrder) {
            for (i in 0..count) {
                heap[i] = None
            }
        }
        count = 0
        if (hasIter) { invalidateIterators() }
    }

    /**
     * 复制队列元素，小型有序队列采用出队顺序，其他队列采用内部堆序。按此顺序读取不调用比较器。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。引用元素仍与容器共享对象。
     * @throws IllegalStateException 比较期间重入本队列。
     */
    public func toArray(): Array<T> {
        if (let IntegerKeys(queue) <- ordering) {
            return storageValue<Array<Int64>, Array<T>>(queue.toArray())
        }
        if (let StringKeys(sq) <- ordering) {
            return storageValue<Array<String>, Array<T>>(sq.toArray())
        }
        checkReadable("Cannot snapshot PriorityQueue during an active modification")
        if (Array<T>() is Array<Int64>) {
            let out = Array<Int64>(count, repeat: 0)
            if (count > 0) { intHeap.copyTo(out, 0, 0, count) }
            return storageValue<Array<Int64>, Array<T>>(out)
        }
        if (Array<T>() is Array<String>) {
            if (limit <= OrderedQueueLimit) {
                return Array<T>(count, { i => readUnchecked(i) })
            }
            let out = Array<String>(count, repeat: "")
            if (count > 0) { strHeap.copyTo(out, 0, 0, count) }
            return storageValue<Array<String>, Array<T>>(out)
        }
        Array<T>(count, { i => readUnchecked(i) })
    }

    /**
     * 借用当前容器遍历队列元素，小型有序队列采用出队顺序，其他队列采用内部堆序。按此顺序读取不调用比较器。
     *
     * 成功入队、出队或清空非空队列会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。修改回调中推进仍有效的迭代器会抛出 `IllegalStateException`。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     * @throws IllegalStateException 比较期间重入本队列。
     */
    public func iterator(): Iterator<T> {
        if (let IntegerKeys(queue) <- ordering) {
            return storageValue<Iterator<Int64>, Iterator<T>>(queue.iteratorFor(Some(this)))
        }
        checkReadable("Cannot iterate PriorityQueue during an active modification")
        let existing: Option<PqModToken<T>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PqModToken<T>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        PriorityQueueIterator<T>(token)
    }

    internal func checkReadable(message: String): Unit {
        if (accessState < 0) {
            throw IllegalStateException(message)
        }
    }

    internal func readUnchecked(index: Int64): T {
        if (let StringKeys(sq) <- ordering) { return storageValue<String, T>(sq.readUnchecked(index)) }
        if (Array<T>() is Array<String> && limit <= OrderedQueueLimit) {
            return storageValue<String, T>(strHeap[count - index - 1])
        }
        if (usesPackedOrder) { return plain[count - index - 1] }
        if (let Some(list) <- ordered) { return list[count - index - 1] }
        itemAt(index, intHeap, strHeap)
    }

    @Frozen
    private func checkIdle(message: String): Unit {
        if (accessState != 0) {
            throw IllegalStateException(message)
        }
    }

    @Frozen
    @OverflowWrapping
    private func findSiftUpHole(value: T): Int64 {
        let comparator = ordering.general[0]
        let integers = intHeap
        let strings = strHeap
        var hole = count
        accessState = -1
        try {
            while (hole > 0) {
                let parent = (hole - 1) >> 1
                if (comparator(value, itemAt(parent, integers, strings)) < 0) {
                    hole = parent
                } else {
                    break
                }
            }
        } finally {
            accessState = 0
        }
        hole
    }

    // i < newCount / 2 guarantees 2*i + 2 <= newCount even at the Int64 limit.
    @Frozen
    @OverflowWrapping
    private func findSiftDownPath(last: T, newCount: Int64): (UInt64, Int64) {
        let comparator = ordering.general[0]
        let integers = intHeap
        let strings = strHeap
        var i: Int64 = 0
        // LSB-first bit per level: 0 = left child, 1 = right child. Tree depth is <= 62.
        var path: UInt64 = 0u64
        var depth: Int64 = 0
        let half = newCount >> 1
        accessState = -1
        try {
            while (i < half) {
                let left = (i << 1) + 1
                let right = left + 1
                let leftVal = itemAt(left, integers, strings)
                let rightVal = if (right < newCount) { itemAt(right, integers, strings) } else { leftVal }
                let takeRight = right < newCount && comparator(rightVal, leftVal) < 0
                let bestVal = if (takeRight) { rightVal } else { leftVal }
                let best = if (takeRight) { right } else { left }
                path |= (if (takeRight) { 1u64 } else { 0u64 }) << UInt64(depth)
                if (Array<T>() is Array<String> || comparator(bestVal, last) < 0) {
                    depth++
                    i = best
                } else {
                    break
                }
            }
            // Rebound without writing the heap. Only the retained path prefix is committed.
            if (Array<T>() is Array<String>) {
                while (depth > 0 && comparator(last, itemAt(i, integers, strings)) < 0) {
                    i = (i - 1) >> 1
                    depth--
                }
            }
        } finally {
            accessState = 0
        }
        (path, depth)
    }

    @Frozen
    private func itemAt(index: Int64, integers: Array<Int64>, strings: Array<String>): T {
        if (Array<T>() is Array<Int64>) {
            return storageValue<Int64, T>(integers[index])
        }
        if (Array<T>() is Array<String>) {
            return storageValue<String, T>(strings[index])
        }
        match (heap[index]) {
            case Some(value) => value
            case None => throw IllegalStateException("PriorityQueue heap slot unexpectedly empty")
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

/**
 * 为实现 `Comparable` 的元素提供按自然顺序构造最小优先队列的入口。
 */
extend<T> PriorityQueue<T> where T <: Comparable<T> {
    // Without @Frozen here, cjc 1.3.0-alpha.15 -O2 combined clients can call a null String comparator.
    /**
     * 按元素自然顺序创建空队列，最小元素先出队。自然比较须与小于运算一致；需要降序时请使用带比较器的构造器。
     *
     * @param maxSize 允许同时入队的元素数上限，可以为零。
     * @return 不按上限预分配的新队列。`Int64` 和 `String` 使用堆序存储。
     * @throws IllegalArgumentException 元素数上限为负数。
     */
    @Frozen
    public static func natural(maxSize: Int64): PriorityQueue<T> {
        if (Array<T>() is Array<Int64>) {
            return PriorityQueue<T>(Int64PriorityQueue(maxSize))
        }
        if (Array<T>() is Array<String>) {
            return PriorityQueue<T>(StringPriorityQueue(maxSize))
        }
        if (Array<T>() is Array<Int32> || Array<T>() is Array<UInt64> || Array<T>() is Array<UInt32>) {
            return PriorityQueue<T>(maxSize, { a, b => if (a < b) { -1 } else { 0 } })
        }
        // Both heap and sorted storage only ask whether a precedes b.
        PriorityQueue<T>(maxSize, { a, b =>
            match (a.compare(b)) {
                case Ordering.LT => -1
                case _ => 0
            }
        })
    }
}

// Both callers restrict count to the initialized prefix of at most OrderedQueueLimit slots.
@Frozen
@OverflowWrapping
private func sortedGap<T>(slots: Array<T>, count: Int64, value: T, compare: (T, T) -> Int64): Int64 {
    var base: Int64 = 0
    var span = count
    // With at least three candidates both outcomes leave another full probe.
    while (span >= 3) {
        let half = span >> 1
        let mid = base + half
        let right = compare(value, slots[mid]) < 0
        base = if (right) { mid + 1 } else { base }
        span = if (right) { span - half - 1 } else { half }
        let nextHalf = span >> 1
        let next = base + nextHalf
        if (compare(value, slots[next]) < 0) {
            base = next + 1
            span -= nextHalf + 1
        } else {
            span = nextHalf
        }
    }
    if (span == 2 && compare(value, slots[base + 1]) < 0) { return base + 2 }
    if (span > 0 && compare(value, slots[base]) < 0) { return base + 1 }
    base
}
