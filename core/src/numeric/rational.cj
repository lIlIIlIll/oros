package oros.numeric

import std.math.numeric.BigInt

/// An immutable rational number kept in lowest terms with a positive denominator.
public struct Rational <: Comparable<Rational> & Hashable & ToString {
    /// Signed reduced numerator.
    public let numerator: BigInt
    /// Reduced denominator; always positive and 1 for zero.
    public let denominator: BigInt

    /// Normalize the value. A zero denominator throws IllegalArgumentException.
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

    /// Exact structural equality, equivalent to value equality for normalized rationals.
    public operator func ==(other: Rational): Bool {
        numerator == other.numerator && denominator == other.denominator
    }

    /// Exact addition over a shared factor of the denominators.
    public operator func +(right: Rational): Rational {
        combine(right.numerator, right.denominator)
    }

    /// Exact subtraction over a shared factor of the denominators.
    public operator func -(right: Rational): Rational {
        combine(-right.numerator, right.denominator)
    }

    private func combine(top: BigInt, bottom: BigInt): Rational {
        let divisor = gcdBigInt(denominator, bottom)
        let leftScale = bottom / divisor
        let rightScale = denominator / divisor
        Rational(numerator * leftScale + top * rightScale, denominator * leftScale)
    }

    /// Exact multiplication with cross-cancellation before multiplying.
    public operator func *(right: Rational): Rational {
        let leftDivisor = gcdBigInt(numerator, right.denominator)
        let rightDivisor = gcdBigInt(right.numerator, denominator)
        Rational(
            (numerator / leftDivisor) * (right.numerator / rightDivisor),
            (denominator / rightDivisor) * (right.denominator / leftDivisor)
        )
    }

    /// Exact division with cross-cancellation. Division by zero throws ArithmeticException.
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

    /// Exact value ordering by cross multiplication; both denominators are positive.
    public func compare(other: Rational): Ordering {
        (numerator * other.denominator).compare(other.numerator * denominator)
    }

    /// Hash of the canonical numerator and denominator.
    public func hashCode(): Int64 {
        var hasher = DefaultHasher()
        hasher.write(numerator.hashCode())
        hasher.write(denominator.hashCode())
        hasher.finish()
    }

    /// Integer spelling when the denominator is 1; otherwise numerator/denominator.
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
