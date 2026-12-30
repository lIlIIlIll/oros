package oros.numeric

import std.math.numeric.BigInt
import std.sort.sort

/**
 * 非空整数样本的精确统计摘要。
 */
public struct IntegerSummary {
    /**
     * 统计样本个数。
     *
     * @return 包含重复项的正整数计数。
     */
    public let count: Int64
    /**
     * 标识样本下界。
     *
     * @return 样本中的最小整数。
     */
    public let minimum: Int64
    /**
     * 标识样本上界。
     *
     * @return 样本中的最大整数。
     */
    public let maximum: Int64
    /**
     * 以有理数表示算术平均值。
     *
     * @return 样本总和除以样本数的精确结果。
     */
    public let mean: Rational
    /**
     * 以有理数表示中位数。
     *
     * @return 排序后中间一项的值，偶数项时为中间两项的精确均值。
     */
    public let median: Rational

    init(count: Int64, minimum: Int64, maximum: Int64, mean: Rational, median: Rational) {
        this.count = count
        this.minimum = minimum
        this.maximum = maximum
        this.mean = mean
        this.median = median
    }
}

/**
 * 在副本上排序并以任意精度整数求和，不改变原数组顺序。
 *
 * @param samples 待统计的整数数组，可包含重复值。
 * @return 精确统计摘要，输入为空时为 None。
 */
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
