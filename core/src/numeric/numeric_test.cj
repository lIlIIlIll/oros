package oros.numeric

import std.math.numeric.BigInt
import std.unittest.*
import std.unittest.testmacro.*

@Test
func rationalNormalizationAndFormatting(): Unit {
    let half = Rational(BigInt(2), BigInt(4))
    @Expect(half.numerator, BigInt(1))
    @Expect(half.denominator, BigInt(2))
    @Expect(half.toString(), "1/2")

    let negated = Rational(BigInt(-3), BigInt(6))
    @Expect(negated.numerator, BigInt(-1))
    @Expect(negated.denominator, BigInt(2))
    @Expect(negated.toString(), "-1/2")

    let flipped = Rational(BigInt(3), BigInt(-6))
    @Expect(flipped.numerator, BigInt(-1))
    @Expect(flipped.denominator, BigInt(2))

    let zero = Rational(BigInt(0), BigInt(-99))
    @Expect(zero.numerator, BigInt(0))
    @Expect(zero.denominator, BigInt(1))
    @Expect(zero.toString(), "0")

    let integer = Rational(BigInt(12), BigInt(4))
    @Expect(integer.numerator, BigInt(3))
    @Expect(integer.denominator, BigInt(1))
    @Expect(integer.toString(), "3")

    @ExpectThrows[IllegalArgumentException](Rational(BigInt(1), BigInt(0)))
    @ExpectThrows[IllegalArgumentException](Rational(BigInt(0), BigInt(0)))
}

@Test
func rationalArithmeticComparisonAndHashing(): Unit {
    let oneThird = Rational(BigInt(1), BigInt(3))
    let oneSixth = Rational(BigInt(1), BigInt(6))
    let half = Rational(BigInt(1), BigInt(2))

    @Expect((oneThird + oneSixth), half)
    @Expect((half - oneThird), oneSixth)
    @Expect((oneThird * oneSixth), Rational(BigInt(1), BigInt(18)))
    @Expect((oneThird / oneSixth), Rational(BigInt(2), BigInt(1)))

    let negative = Rational(BigInt(-3), BigInt(4))
    @Expect((negative + negative), Rational(BigInt(-3), BigInt(2)))
    @Expect((negative * Rational(BigInt(8), BigInt(-9))), Rational(BigInt(2), BigInt(3)))
    @Expect((negative / Rational(BigInt(9), BigInt(8))), Rational(BigInt(-2), BigInt(3)))

    @Expect(oneSixth < oneThird, true)
    @Expect(oneThird <= oneThird, true)
    @Expect(oneThird > oneSixth, true)
    @Expect(oneThird == Rational(BigInt(2), BigInt(6)), true)
    @Expect(oneThird != half, true)
    @Expect(oneThird.compare(half), Ordering.LT)
    @Expect(oneThird.compare(Rational(BigInt(2), BigInt(6))), Ordering.EQ)
    @Expect(half.compare(oneThird), Ordering.GT)
    @Expect(negative.compare(Rational(BigInt(-1), BigInt(1))), Ordering.GT)

    let equivalent = Rational(BigInt(2), BigInt(6))
    @Expect(oneThird.hashCode(), equivalent.hashCode())

    @ExpectThrows[ArithmeticException](oneThird / Rational(BigInt(0), BigInt(5)))
}

@Test
func rationalLargeNumeratorsReduceBeforeMultiplying(): Unit {
    let huge = BigInt.parse("1234567890123456789012345678901234567890")
    let scale = BigInt.parse("98765432109876543210987654321")
    let left = Rational(huge * scale, scale)
    let right = Rational(BigInt(7) * scale, huge * scale)
    @Expect(left, Rational(huge, BigInt(1)))
    @Expect(left * right, Rational(BigInt(7), BigInt(1)))
    @Expect(left / right, Rational(huge * huge, BigInt(7)))
    @Expect(left.compare(right), Ordering.GT)
}

@Test
func describeIntegersPreservesInputAndHandlesOddSamples(): Unit {
    let input: Array<Int64> = [7, -3, 4, 4, 100]
    let original = input.clone()
    let summary = describeIntegers(input) ?? throw IllegalStateException("Expected summary")
    @Expect(input, original)
    @Expect(summary.count, 5)
    @Expect(summary.minimum, -3)
    @Expect(summary.maximum, 100)
    @Expect(summary.mean, Rational(BigInt(112), BigInt(5)))
    @Expect(summary.median, Rational(BigInt(4), BigInt(1)))

    @Expect(describeIntegers([]).isNone(), true)
}

@Test
func describeIntegersUsesExactEvenMedianAndInt64Extremes(): Unit {
    let input: Array<Int64> = [Int64.Max, Int64.Min, 0, 1]
    let original = input.clone()
    let summary = describeIntegers(input) ?? throw IllegalStateException("Expected summary")
    @Expect(input, original)
    @Expect(summary.count, 4)
    @Expect(summary.minimum, Int64.Min)
    @Expect(summary.maximum, Int64.Max)
    @Expect(summary.mean, Rational(BigInt(0), BigInt(1)))
    @Expect(summary.median, Rational(BigInt(1), BigInt(2)))

    let extremes: Array<Int64> = [Int64.Max, Int64.Min]
    let extremeSummary = describeIntegers(extremes) ?? throw IllegalStateException("Expected summary")
    @Expect(extremeSummary.mean, Rational(BigInt(-1), BigInt(2)))
    @Expect(extremeSummary.median, Rational(BigInt(-1), BigInt(2)))

    for (endpoint in [Int64.Min, Int64.Max]) {
        let pair = describeIntegers([endpoint, endpoint]) ?? throw IllegalStateException("Expected pair")
        @Expect(pair.mean, Rational(BigInt(endpoint), BigInt(1)))
        @Expect(pair.median, pair.mean)
    }

    let oddExtreme: Array<Int64> = [Int64.Max, Int64.Min, Int64.Min]
    let oddSummary = describeIntegers(oddExtreme) ?? throw IllegalStateException("Expected summary")
    @Expect(oddSummary.median, Rational(BigInt(Int64.Min), BigInt(1)))
    @Expect(oddSummary.mean, Rational(BigInt(Int64.Min) * BigInt(2) + BigInt(Int64.Max), BigInt(3)))
}
