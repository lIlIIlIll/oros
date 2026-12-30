package oros.numeric

import std.math.numeric.BigInt

/**
 * 以任意精度整数表示的不可变有理数，始终约分且分母为正。
 */
public struct Rational <: Comparable<Rational> & Hashable & ToString {
    /**
     * 记录数值的符号和约分后的分子。
     *
     * @return 最简形式的有符号分子。
     */
    public let numerator: BigInt
    /**
     * 记录约分后的正分母。
     *
     * @return 最简形式的分母，零值时为 1。
     */
    public let denominator: BigInt

    /**
     * 约去公因数并把负号移到分子，零统一表示为 0/1。
     *
     * @param numerator 原始分子。
     * @param denominator 非零分母，允许负数。
     * @throws IllegalArgumentException 分母为零。
     */
    public init(numerator: BigInt, denominator: BigInt) {
        if (denominator == BigInt(0)) {
            throw IllegalArgumentException("Rational denominator must not be zero")
        }
        var top = numerator
        var bottom = denominator
        if (bottom < BigInt(0)) {
            top = -top
            bottom = -bottom
        }
        if (top == BigInt(0)) {
            bottom = BigInt(1)
        } else {
            let divisor = gcdBigInt(top, bottom)
            top = top / divisor
            bottom = bottom / divisor
        }
        this.numerator = top
        this.denominator = bottom
    }

    /**
     * 按最简分子和分母判断精确相等。
     *
     * @param other 参与比较的另一个有理数。
     * @return 两者数值相等时为 true。
     */
    public operator func ==(other: Rational): Bool {
        numerator == other.numerator && denominator == other.denominator
    }

    /**
     * 利用分母公因数通分并精确相加。
     *
     * @param right 右侧加数。
     * @return 约分后的和。
     */
    public operator func +(right: Rational): Rational {
        combine(right.numerator, right.denominator)
    }

    /**
     * 利用分母公因数通分并精确相减。
     *
     * @param right 右侧减数。
     * @return 当前值减去右侧值的最简结果。
     */
    public operator func -(right: Rational): Rational {
        combine(-right.numerator, right.denominator)
    }

    private func combine(top: BigInt, bottom: BigInt): Rational {
        let divisor = gcdBigInt(denominator, bottom)
        let leftScale = bottom / divisor
        let rightScale = denominator / divisor
        Rational(numerator * leftScale + top * rightScale, denominator * leftScale)
    }

    /**
     * 交叉约分后精确相乘。
     *
     * @param right 右侧因数。
     * @return 约分后的积。
     */
    public operator func *(right: Rational): Rational {
        let leftDivisor = gcdBigInt(numerator, right.denominator)
        let rightDivisor = gcdBigInt(right.numerator, denominator)
        Rational(
            (numerator / leftDivisor) * (right.numerator / rightDivisor),
            (denominator / rightDivisor) * (right.denominator / leftDivisor)
        )
    }

    /**
     * 交叉约分后精确相除。
     *
     * @param right 非零除数。
     * @return 当前值除以右侧值的最简结果。
     * @throws ArithmeticException 除数为零。
     */
    public operator func /(right: Rational): Rational {
        if (right.numerator == BigInt(0)) {
            throw ArithmeticException("Rational division by zero")
        }
        let leftDivisor = gcdBigInt(numerator, right.numerator)
        let rightDivisor = gcdBigInt(denominator, right.denominator)
        Rational(
            (numerator / leftDivisor) * (right.denominator / rightDivisor),
            (denominator / rightDivisor) * (right.numerator / leftDivisor)
        )
    }

    /**
     * 交叉相乘以比较数值，不经过浮点转换。
     *
     * @param other 作为比较基准的有理数。
     * @return 当前值相对基准的小于、等于或大于关系。
     */
    public func compare(other: Rational): Ordering {
        (numerator * other.denominator).compare(other.numerator * denominator)
    }

    /**
     * 组合最简分子与分母的哈希值。
     *
     * @return 相等有理数共享的哈希码。
     */
    public func hashCode(): Int64 {
        var hasher = DefaultHasher()
        hasher.write(numerator.hashCode())
        hasher.write(denominator.hashCode())
        hasher.finish()
    }

    /**
     * 按最简形式输出数值。
     *
     * @return 分母为 1 时仅输出整数，否则输出 `分子/分母`。
     */
    public func toString(): String {
        if (denominator == BigInt(1)) {
            numerator.toString()
        } else {
            "${numerator.toString()}/${denominator.toString()}"
        }
    }
}

private func gcdBigInt(left: BigInt, right: BigInt): BigInt {
    var a = if (left < BigInt(0)) { -left } else { left }
    var b = if (right < BigInt(0)) { -right } else { right }
    while (b != BigInt(0)) {
        let remainder = a % b
        a = b
        b = remainder
    }
    a
}
