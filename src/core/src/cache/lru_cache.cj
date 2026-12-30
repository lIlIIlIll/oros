package oros.cache

import oros.time.{Clock, MonotonicInstant, SystemClock}
import std.collection.{HashMap, LinkedList, LinkedListNode}
import std.sync.Mutex

// Recency moves on every hit. The separate write queue moves only on put, so expiry
// never has to scan live entries and a hot key cannot accumulate stale timer records.
private class Entry<K, V> {
    let key: K
    let value: V
    var older: ?Entry<K, V> = None
    var newer: ?Entry<K, V> = None
    var expiry: ?LinkedListNode<(MonotonicInstant, K)> = None

    init(key: K, value: V) {
        this.key = key
        this.value = value
    }
}

/**
 * 按条目数限制容量的线程安全 LRU 缓存。值只共享，不复制或关闭。键的哈希和相等比较在锁内执行，须稳定、不阻塞、不抛异常且不重入。操作预期均摊常数时间，单次可清理全部条目。
 */
public class LruCache<K, V> where K <: Hashable & Equatable<K> {
    private let gate = Mutex()
    private let capacity: Int64
    private let ttl: ?Duration
    private let clock: Clock
    private let index = HashMap<K, Entry<K, V>>()
    private let writes = LinkedList<(MonotonicInstant, K)>()
    private var oldest: ?Entry<K, V> = None
    private var newest: ?Entry<K, V> = None
    private var latest: ?MonotonicInstant = None

    /**
     * 创建空缓存，按写入时间计算过期，不启动定时器。
     *
     * @param capacity 允许同时保留的最多条目数。
     * @param ttl 正的存活时长，默认 None 表示不过期。
     * @param clock 用于采样单调时间的时钟，默认为 SystemClock()。
     * @throws IllegalArgumentException 容量或指定的存活时长不为正数。
     */
    public init(capacity: Int64, ttl!: ?Duration = None, clock!: Clock = SystemClock()) {
        if (capacity <= 0) { throw IllegalArgumentException("Cache capacity must be positive") }
        if (let Some(limit) <- ttl && limit <= Duration.Zero) {
            throw IllegalArgumentException("Cache TTL must be positive")
        }
        this.capacity = capacity
        this.ttl = ttl
        this.clock = clock
    }

    /**
     * 查找并将命中项提升为最近使用，不延长存活时间。
     *
     * @param key 用于匹配缓存条目的键。
     * @return 共享的值；未命中或已到达过期时刻时为 None。
     */
    public func get(key: K): ?V {
        let sample = sampleTime()
        synchronized(gate) {
            expire(sample)
            if (let Some(entry) <- index.get(key)) {
                if (entry.newer.isSome()) {
                    unlink(entry)
                    promote(entry)
                }
                return Some(entry.value)
            }
            None
        }
    }

    /**
     * 清理过期项后写入并重新计时，超容量时淘汰最久未使用项。
     *
     * @param key 待插入或覆盖的键。
     * @param value 由缓存共享的新值。
     * @return 替换前仍有效的值；新增或原值已过期时为 None。
     */
    public func put(key: K, value: V): ?V {
        let sample = sampleTime()
        let entry = Entry<K, V>(key, value)
        synchronized(gate) {
            expire(sample)
            if (let Some(now) <- latest) { entry.expiry = Some(writes.addLast((now, key))) }
            let prior = try {
                index.add(key, entry)
            } catch (failure: Error) {
                removeWrite(entry)
                throw failure
            }
            if (let Some(old) <- prior) {
                detach(old)
            } else if (index.size > capacity) {
                if (let Some(victim) <- oldest) { erase(victim.key) }
            }
            promote(entry)
            prior.map { old => old.value }
        }
    }

    /**
     * 移除指定项，不改变其他有效项的使用顺序。
     *
     * @param key 待移除的键。
     * @return 被移除的有效值；缺失或已过期时为 None。
     */
    public func remove(key: K): ?V {
        let sample = sampleTime()
        synchronized(gate) {
            expire(sample)
            erase(key)
        }
    }

    /**
     * 清理已过期条目并计数。
     *
     * @return 本次采样时仍有效的条目数。
     */
    public func size(): Int64 {
        let sample = sampleTime()
        synchronized(gate) {
            expire(sample)
            index.size
        }
    }

    /**
     * 释放对所有条目的引用，不调用值的清理回调。
     */
    public func clear(): Unit {
        synchronized(gate) {
            index.clear()
            writes.clear()
            oldest = None
            newest = None
        }
    }

    private func sampleTime(): ?MonotonicInstant {
        if (ttl.isSome()) { Some(clock.now()) } else { None }
    }

    private func expire(sample: ?MonotonicInstant): Unit {
        if (let Some(now) <- sample && let Some(limit) <- ttl) {
            // Clock calls are outside the mutex. A slower caller must not regress the write queue.
            if (let Some(previous) <- latest && now <= previous) { return }
            latest = Some(now)
            while (let Some((written, key)) <- writes.first) {
                if (now - written < limit) { break }
                erase(key)
            }
        }
    }

    private func erase(key: K): ?V {
        if (let Some(entry) <- index.remove(key)) {
            detach(entry)
            return Some(entry.value)
        }
        None
    }

    private func removeWrite(entry: Entry<K, V>): Unit {
        if (let Some(node) <- entry.expiry) { writes.remove(node) }
    }

    private func detach(entry: Entry<K, V>): Unit {
        removeWrite(entry)
        unlink(entry)
    }

    private func unlink(entry: Entry<K, V>): Unit {
        if (let Some(left) <- entry.older) { left.newer = entry.newer } else { oldest = entry.newer }
        if (let Some(right) <- entry.newer) { right.older = entry.older } else { newest = entry.older }
    }

    private func promote(entry: Entry<K, V>): Unit {
        entry.older = newest
        entry.newer = None
        if (let Some(last) <- newest) { last.newer = Some(entry) } else { oldest = Some(entry) }
        newest = Some(entry)
    }
}
