package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64PriorityQueueIterator <: Iterator<Int64> {
    private var token: ?PackedIteratorToken<Int64PriorityQueue>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: PackedIteratorToken<Int64PriorityQueue>) {
        this.token = Some(token)
    }

    public func next(): Option<Int64> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(pq) => pq
                case None =>
                    token = None
                    throw ConcurrentModificationException("Int64PriorityQueue was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64PriorityQueue was modified during iteration")
        }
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
 * 按自然升序出队的有界整数最小堆。使用连续的整数槽位，不调用用户比较器。遍历和快照保留堆序，不保证整体有序。
 *
 * 不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class Int64PriorityQueue <: Iterable<Int64> {
    private let limit: Int64
    private var heap = Array<Int64>()
    private var count: Int64 = 0
    private var activeToken: ?WeakRef<PackedIteratorToken<Int64PriorityQueue>> = None

    /**
     * 创建空整数最小堆，不按上限预分配存储。
     *
     * @param maxSize 元素数上限，允许为零。
     * @throws IllegalArgumentException `maxSize` 为负数。
     */
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Int64PriorityQueue maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /**
     * 以常数时间统计当前元素数。
     *
     * @return 已存元素数，不超过 `maxSize`。
     */
    public prop size: Int64 {
        get() { count }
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
        get() { count == 0 }
    }

    /**
     * 在常数时间内查看最小整数，不移除元素，不影响迭代器。
     *
     * @return 下一个将出队的元素；空队列返回 `None`。
     */
    public func peek(): Option<Int64> {
        if (count == 0) {
            return None
        }
        Some(heap[0])
    }

    /**
     * 加入一个元素，满队列不会淘汰现有元素。调整堆序耗时 `O(log n)`，扩容时另需复制已有元素。
     *
     * @param value 要入队的元素，允许重复。
     * @throws IllegalStateException 元素数已达 `maxSize`。
     */
    public func push(value: Int64): Unit {
        if (count == limit) {
            throw IllegalStateException("Int64PriorityQueue has reached maxSize (${limit})")
        }
        if (count == heap.size) {
            let next = Array<Int64>(nextOrderCapacity(heap.size, limit), repeat: 0)
            if (count > 0) {
                heap.copyTo(next, 0, 0, count)
            }
            heap = next
        }
        let slots = heap
        var pos = count
        while (pos > 0) {
            let parent = (pos - 1) >> 1
            let parentVal = slots[parent]
            if (value < parentVal) {
                slots[pos] = parentVal
                pos = parent
            } else {
                break
            }
        }
        slots[pos] = value
        count++
        if (activeToken.isSome()) {
            invalidateIterators()
        }
    }

    /**
     * 移除并返回最小整数。调整堆序耗时 `O(log n)`。
     *
     * @return 出队的元素；队列为空时返回 `None` 且不使迭代器失效。
     */
    public func pop(): Option<Int64> {
        if (count == 0) {
            return None
        }
        let slots = heap
        let top = slots[0]
        let newCount = count - 1
        if (newCount > 0) {
            let last = slots[newCount]
            let half = newCount >> 1
            var pos: Int64 = 0
            while (pos < half) {
                let left = (pos << 1) + 1
                let right = left + 1
                let leftVal = slots[left]
                let rightVal = if (right < newCount) { slots[right] } else { leftVal }
                let takeRight = rightVal < leftVal
                let best = if (takeRight) { right } else { left }
                let bestVal = if (takeRight) { rightVal } else { leftVal }
                if (bestVal < last) {
                    slots[pos] = bestVal
                    pos = best
                } else {
                    break
                }
            }
            slots[pos] = last
        }
        count = newCount
        if (activeToken.isSome()) {
            invalidateIterators()
        }
        Some(top)
    }

    /**
     * 移除全部待出队元素，保留已分配容量。为空时不影响已有迭代器。
     */
    public func clear(): Unit {
        if (count == 0) {
            return
        }
        count = 0
        if (activeToken.isSome()) {
            invalidateIterators()
        }
    }

    /**
     * 复制队列元素，按内部堆序排列，不保证整体升序。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。
     */
    public func toArray(): Array<Int64> {
        if (count == 0) {
            return Array<Int64>()
        }
        let out = Array<Int64>(count, repeat: 0)
        heap.copyTo(out, 0, 0, count)
        out
    }

    /**
     * 借用当前容器遍历队列元素，按内部堆序排列，不保证整体升序。
     *
     * 成功入队、出队或清空非空队列会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     */
    public func iterator(): Iterator<Int64> {
        iteratorFor(None)
    }

    internal func iteratorFor(container: ?Object): Iterator<Int64> {
        let existing: Option<PackedIteratorToken<Int64PriorityQueue>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PackedIteratorToken<Int64PriorityQueue>(this, container)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        Int64PriorityQueueIterator(token)
    }

    internal func readUnchecked(index: Int64): Int64 {
        heap[index]
    }

    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.invalidate()
            }
            activeToken = None
        }
    }
}
