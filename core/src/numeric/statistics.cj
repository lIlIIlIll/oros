package oros.numeric

import std.math.numeric.BigInt
import std.sort.sort

/// Exact summary of a nonempty Int64 sample.
public struct IntegerSummary {
    /// Number of samples.
    public let count: Int64
    /// Smallest sample.
    public let minimum: Int64
    /// Largest sample.
    public let maximum: Int64
    /// Exact arithmetic mean.
    public let mean: Rational
    /// Exact middle value, or the exact mean of the two middle values.
    public let median: Rational

    init(count: Int64, minimum: Int64, maximum: Int64, mean: Rational, median: Rational) {
        this.count = count
        this.minimum = minimum
        this.maximum = maximum
        this.mean = mean
        this.median = median
    }
}

/// Summarize a nonempty sample exactly. Returns None for an empty sample and never reorders the input.
public func describeIntegers(samples: Array<Int64>): ?IntegerSummary {
    if (samples.isEmpty()) { return None }
    let ordered = samples.clone()
    sort(ordered)
    var total = BigInt(0)
    for (value in ordered) {
        total += BigInt(value)
    }
    let middle = ordered.size / 2
    let median = if (ordered.size % 2 == 1) {
        Rational(BigInt(ordered[middle]), BigInt(1))
    } else {
        Rational(BigInt(ordered[middle - 1]) + BigInt(ordered[middle]), BigInt(2))
    }
    Some(IntegerSummary(
        ordered.size,
        ordered[0],
        ordered[ordered.size - 1],
        Rational(total, BigInt(ordered.size)),
        median
    ))
}
