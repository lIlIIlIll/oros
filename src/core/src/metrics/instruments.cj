package oros.metrics

import std.sync.Mutex

// Reject before any value, count or bucket is changed, regardless of compiler overflow mode.
private func checkedAdd(value: Int64, delta: Int64): Int64 {
    if ((delta > 0 && value > Int64.Max - delta) || (delta < 0 && value < Int64.Min - delta)) {
        throw OverflowException("Metric exceeds Int64 range")
    }
    value + delta
}

/// Thread-safe monotone Int64 counter, initially zero. No implicit resets.
public class Counter {
    private let gate = Mutex()
    private var current: Int64 = 0

    public init() {}

    public prop value: Int64 { get() { synchronized(gate) { current } } }

    /// Negative increments are invalid. Overflow leaves the counter unchanged.
    public func add(delta: Int64): Unit {
        if (delta < 0) { throw IllegalArgumentException("Negative counter increment") }
        synchronized(gate) { current = checkedAdd(current, delta) }
    }
}

/// Thread-safe signed Int64 measurement, initially zero.
public class Gauge {
    private let gate = Mutex()
    private var current: Int64 = 0

    public init() {}

    public prop value: Int64 { get() { synchronized(gate) { current } } }

    public func set(value: Int64): Unit { synchronized(gate) { current = value } }

    /// Atomically adjust in either direction. Overflow leaves the gauge unchanged.
    public func add(delta: Int64): Unit { synchronized(gate) { current = checkedAdd(current, delta) } }
}

/// Immutable cumulative distribution. The last bucket has no finite upper bound.
public struct HistogramSnapshot {
    private let bounds: Array<Int64>
    private let totals: Array<Int64>
    public let count: Int64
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

    /// Number of buckets including the final +Inf bucket.
    public prop bucketCount: Int64 { get() { totals.size } }

    /// Inclusive bound, or None for +Inf. An invalid index throws IndexOutOfBoundsException.
    public func upperBound(index: Int64): ?Int64 {
        if (index == bounds.size) { return None }
        Some(bounds[index])
    }

    /// Number of observations less than or equal to this bucket's upper bound.
    public func cumulativeCount(index: Int64): Int64 { totals[index] }
}

/// Fixed, thread-safe histogram with a checked signed sum. No observation history is retained.
public class Histogram {
    private let gate = Mutex()
    private let bounds: Array<Int64>
    private let frequencies: Array<Int64>
    private var count: Int64 = 0
    private var sum: Int64 = 0

    /// Snapshot up to 256 strictly increasing finite bounds. An empty array means only +Inf.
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

    /// O(log buckets). Reject count or sum overflow before publishing any part of the observation.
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

    /// O(buckets) independent snapshot at one observation boundary.
    public func snapshot(): HistogramSnapshot {
        synchronized(gate) { HistogramSnapshot(bounds, frequencies, sum) }
    }
}
