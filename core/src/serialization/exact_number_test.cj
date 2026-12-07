package oros.serialization

@When[test]
import std.math.numeric.{BigInt, Decimal}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class ExactNumberTest {
    @TestCase
    func exactConversion(): Unit {
        @Expect(ExactNumber("1.0").toInt64Exact(), 1)
        @Expect(ExactNumber("1e3").toInt64Exact(), 1000)
        @Expect(ExactNumber("-9223372036854775808.0").toInt64Exact(), Int64.Min)
        @Expect(ExactNumber("9223372036854775807e0").toInt64Exact(), Int64.Max)
        @Expect(ExactNumber("18446744073709551615.0").toUInt64Exact(), UInt64.Max)
        @Expect(ExactNumber("-0e99999999999999999999999").toUInt64Exact(), 0u64)
        @AssertThrows[OverflowException](ExactNumber("18446744073709551616").toUInt64Exact())
        @AssertThrows[OverflowException](ExactNumber("-1").toUInt64Exact())
        @AssertThrows[OverflowException](ExactNumber("9223372036854775808.0").toInt64Exact())
        @AssertThrows[OverflowException](ExactNumber("-9223372036854775809").toInt64Exact())
        @AssertThrows[TypeError](ExactNumber("1.5").toInt64Exact())
        @AssertThrows[TypeError](ExactNumber("1.5").toBigIntExact())
        @Expect(ExactNumber("1e-2147483647").toDecimalExact() == Decimal(BigInt(1), Int32.Max))
        @Expect(ExactNumber("1e2147483648").toDecimalExact() == Decimal(BigInt(1), Int32.Min))
        @Expect(ExactNumber("1e2147483650").toDecimalExact() == Decimal(BigInt(100), Int32.Min))
        @AssertThrows[OverflowException](ExactNumber("1e-2147483648").toDecimalExact())
        @Expect(ExactNumber("1.7976931348623157e308").toFloat64() == 1.7976931348623157e308)
        @Expect(ExactNumber("9007199254740993.1").toFloat64(), Float64(9007199254740994i64))
        @Expect(ExactNumber("9007199254740993.1e0").toFloat64(), Float64(9007199254740994i64))
        @Expect(ExactNumber("9007199254740993").toFloat64(), Float64(9007199254740992i64))
        @Expect(ExactNumber("9007199254740995").toFloat64(), Float64(9007199254740996i64))
        @Expect(ExactNumber("2e-324").toFloat64(), Float64.fromBits(0))
        @Expect(ExactNumber("3e-324").toFloat64(), Float64.fromBits(1))
        @Expect(ExactNumber("2.2250738585072014e-308").toFloat64(), Float64.fromBits(1u64 << 52))
        @AssertThrows[OverflowException](ExactNumber("1.7976931348623159e308").toFloat64())
        let midpoint = StringBuilder()
        midpoint.append("9007199254740993.")
        for (_ in 0..1101) { midpoint.append("0") }
        midpoint.append("1")
        @Expect(ExactNumber(midpoint.toString()).toFloat64(), Float64(9007199254740994i64))
        @Expect(ExactNumber("1.0000000596046447753906251").toFloat32().toBits(), 0x3f800001u32)
        @Expect(ExactNumber("1.000000059604644775390625").toFloat32().toBits(), 0x3f800000u32)
        @Expect(ExactNumber("7e-46").toFloat32().toBits(), 0u32)
        @Expect(ExactNumber("8e-46").toFloat32().toBits(), 1u32)
        @Expect(ExactNumber("-0e99999999999999999999").toFloat32().toBits(), 0x80000000u32)
        @Expect(ExactNumber("3.4028234663852886e38").toFloat32().toBits(), 0x7f7fffffu32)
        @AssertThrows[OverflowException](ExactNumber("3.4028236e38").toFloat32())
        @AssertThrows[OverflowException](ExactNumber("1e1000").toFloat64())
        let negativeZero = 1.0 / ExactNumber("-1e-999999999999999999999999").toFloat64()
        @Expect(negativeZero.isInf() && negativeZero < 0.0)
        for (bad in ["", " 1", "1 ", "+1", "00", "1.", "1e+", "-", "NaN", "Infinity", "1x", "１"]) {
            @AssertThrows[IllegalArgumentException](ExactNumber(bad))
        }
    }

    @TestCase
    func exactComparison(): Unit {
        for (token in ["1", "1.0", "1e0", "100e-2", "0.0100e2"]) {
            @Expect(ExactNumber(token).compare(ExactNumber("1")) == Ordering.EQ)
        }
        @Expect(ExactNumber("-0.0").compare(ExactNumber("0e9999999999999999999999")) == Ordering.EQ)
        @Expect(ExactNumber("9007199254740992").compare(ExactNumber("9007199254740993")) == Ordering.LT)
        @Expect(ExactNumber("1e100").compare(ExactNumber("1e99")) == Ordering.GT)
        @Expect(ExactNumber("1e10000000000000000000000").compare(ExactNumber("1e9999999999999999999999")) == Ordering.GT)
        @Expect(ExactNumber("10e9999999999999999999999").compare(ExactNumber("1e10000000000000000000000")) == Ordering.EQ)
        @Expect(ExactNumber("-1e10000000000000000000000").compare(ExactNumber("-1e9999999999999999999999")) == Ordering.LT)
        @Expect(ExactNumber("1e-10000000000000000000000").compare(ExactNumber("1e-9999999999999999999999")) == Ordering.LT)
    }

    @TestCase
    func numericBudget(): Unit {
        let three = Limits(maxNumericConversionDigits: 3)
        let one = Limits(maxNumericConversionDigits: 1)
        @Expect(ExactNumber("1e2").toBigIntExact(limits: three), BigInt(100))
        @Expect(ExactNumber("-0e999999999999999999").toBigIntExact(limits: one), BigInt(0))
        let integerBudget = @AssertThrows[LimitError](ExactNumber("1e3").toBigIntExact(limits: three))
        @Expect(integerBudget.limit, "numeric-conversion")
        let exponentBudget = @AssertThrows[LimitError](ExactNumber("1e1000000000").toBigIntExact())
        @Expect(exponentBudget.limit, "numeric-conversion")
        @Expect(ExactNumber("1e1000000000").toDecimalExact(limits: one) == Decimal(BigInt(1), -1000000000))
        let coefficientBudget = @AssertThrows[LimitError](ExactNumber("1e2147483650").toDecimalExact(limits: one))
        @Expect(coefficientBudget.limit, "numeric-conversion")
        let saturated = @AssertThrows[LimitError](ExactNumber("1e9223372039002259455")
            .toDecimalExact(limits: Limits(maxNumericConversionDigits: Int64.Max)))
        @Expect(saturated.limit, "numeric-conversion")
        let valueBudget = @AssertThrows[LimitError](Value.Integer(12).toBigIntExact(limits: one))
        @Expect(valueBudget.limit, "numeric-conversion")
        let literalBudget = @AssertThrows[LimitError](ExactNumber("-0", limits: Limits(maxNumberBytes: 1)))
        @Expect(literalBudget.limit, "number")
    }

    @TestCase
    func decimalBudgetDependsOnTheNormalizedCoefficient(): Unit {
        let one = Limits(maxNumericConversionDigits: 1)
        for ((integer, text) in [(100, "100.0"), (-100, "-1e2"), (0, "0.00")]) {
            let literal = Value.Number(ExactNumber(text)).toDecimalExact(limits: one)
            @Expect(Value.Integer(integer).toDecimalExact(limits: one) == literal)
        }
        @AssertThrows[LimitError](Value.Integer(100).toBigIntExact(limits: one))
        @AssertThrows[LimitError](Value.Integer(110).toDecimalExact(limits: one))
    }
}
