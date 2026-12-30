package oros.metrics

import std.sync.Mutex

// Reject before any value, count or bucket is changed, regardless of compiler overflow mode.
private func checkedAdd(value: Int64, delta: Int64): Int64 {
    if ((delta > 0 && value > Int64.Max - delta) || (delta < 0 && value < Int64.Min - delta)) {
        throw OverflowException("Metric exceeds Int64 range")
    }
    value + delta
}

/**
 * 线程安全的单调计数器，从零开始且不会自动清零。
 */
public class Counter {
    private let gate = Mutex()
    private var current: Int64 = 0

    /**
     * 创建初值为零的计数器。
     */
    public init() {}

    /**
     * 原子读取累计值。
     *
     * @return 已成功累加的总量。
     */
    public prop value: Int64 { get() { synchronized(gate) { current } } }

    /**
     * 原子地增加计数，失败时保留旧值。
     *
     * @param delta 非负增量，零不改变计数。
     * @throws IllegalArgumentException 增量为负。
     * @throws OverflowException 结果超过 Int64 上限。
     */
    public func add(delta: Int64): Unit {
        if (delta < 0) { throw IllegalArgumentException("Negative counter increment") }
        synchronized(gate) { current = checkedAdd(current, delta) }
    }
}

/**
 * 线程安全的有符号测量值，可以双向调整或直接覆盖。
 */
public class Gauge {
    private let gate = Mutex()
    private var current: Int64 = 0

    /**
     * 创建初值为零的测量器。
     */
    public init() {}

    /**
     * 原子读取当前测量值。
     *
     * @return 最近一次更新后的有符号整数。
     */
    public prop value: Int64 { get() { synchronized(gate) { current } } }

    /**
     * 原子地覆盖原有测量值。
     *
     * @param value 替换旧值的新读数，允许负数。
     */
    public func set(value: Int64): Unit { synchronized(gate) { current = value } }

    /**
     * 原子地调整读数，失败时保留旧值。
     *
     * @param delta 正数表示增加，负数表示减少。
     * @throws OverflowException 调整结果超出 Int64 范围。
     */
    public func add(delta: Int64): Unit { synchronized(gate) { current = checkedAdd(current, delta) } }
}

/**
 * 某一观测边界上的不可变累积分布，最后一个桶覆盖全部观测值。
 */
public struct HistogramSnapshot {
    private let bounds: Array<Int64>
    private let totals: Array<Int64>
    /**
     * 统计全部观测次数。
     *
     * @return 包含重复值的样本数。
     */
    public let count: Int64
    /**
     * 汇总所有观测值。
     *
     * @return 全部样本的有符号和。
     */
    public let sum: Int64

    init(bounds: Array<Int64>, frequencies: Array<Int64>, sum: Int64) {
        // The histogram owns immutable bounds; only the fresh prefix sums escape its lock.
        this.bounds = bounds
        totals = Array<Int64>(frequencies.size, repeat: 0)
        var total: Int64 = 0
        for (i in 0..frequencies.size) {
            total += frequencies[i]
            totals[i] = total
        }
        count = total
        this.sum = sum
    }

    /**
     * 统计包括正无穷桶在内的桶数。
     *
     * @return 有限上界数量加一。
     */
    public prop bucketCount: Int64 { get() { totals.size } }

    /**
     * 查询指定桶的包含式上界。
     *
     * @param index 从零开始且小于 bucketCount 的桶号。
     * @return 有限上界，最后一个桶返回 None 表示正无穷。
     * @throws IndexOutOfBoundsException 桶号越界。
     */
    public func upperBound(index: Int64): ?Int64 {
        if (index == bounds.size) { return None }
        Some(bounds[index])
    }

    /**
     * 统计不超过指定桶上界的观测次数。
     *
     * @param index 从零开始且小于 bucketCount 的桶号。
     * @return 截至该桶的累计次数，最后一个桶返回总次数。
     * @throws IndexOutOfBoundsException 桶号越界。
     */
    public func cumulativeCount(index: Int64): Int64 { totals[index] }
}

/**
 * 使用固定上界的线程安全直方图，保存频次和总和，不保留原始样本。
 */
public class Histogram {
    private let gate = Mutex()
    private let bounds: Array<Int64>
    private let frequencies: Array<Int64>
    private var count: Int64 = 0
    private var sum: Int64 = 0

    /**
     * 复制有限上界并追加正无穷桶。
     *
     * @param upperBounds 至多 256 个严格递增的包含式上界，空数组表示仅有正无穷桶。
     * @throws IllegalArgumentException 上界过多、重复或未严格递增。
     */
    public init(upperBounds: Array<Int64>) {
        if (upperBounds.size > 256) { throw IllegalArgumentException("Too many histogram buckets") }
        bounds = upperBounds.clone()
        for (i in 1..bounds.size) {
            if (bounds[i] <= bounds[i - 1]) { throw IllegalArgumentException("Unordered histogram bounds") }
        }
        frequencies = Array<Int64>(bounds.size + 1, repeat: 0)
    }

    // Reachable state after Int64.Max zero observations, without replaying that many updates.
    @When[test]
    internal static func saturatedForTest(): Histogram {
        let result = Histogram([-1, 0])
        result.count = Int64.Max
        result.frequencies[1] = Int64.Max
        result
    }

    /**
     * 以对数时间定位桶，原子地更新频次、次数和总和。
     *
     * @param value 本次观测的有符号整数。
     * @throws OverflowException 次数或总和超出 Int64 范围，本次观测不生效。
     */
    public func observe(value: Int64): Unit {
        var lo: Int64 = 0
        var hi = bounds.size
        while (lo < hi) {
            let mid = (lo + hi) / 2
            if (bounds[mid] < value) { lo = mid + 1 } else { hi = mid }
        }
        synchronized(gate) {
            let nextCount = checkedAdd(count, 1)
            let nextSum = checkedAdd(sum, value)
            frequencies[lo]++
            count = nextCount
            sum = nextSum
        }
    }

    /**
     * 在一次完整更新的边界上按桶数线性生成快照。
     *
     * @return 不受后续观测影响的累计频次、次数和总和。
     */
    public func snapshot(): HistogramSnapshot {
        synchronized(gate) { HistogramSnapshot(bounds, frequencies, sum) }
    }
}
