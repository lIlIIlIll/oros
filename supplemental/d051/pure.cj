import oros.db.{DbException, DbFailure, DbValue}
import oros.numeric.{Rational, describeIntegers}
import oros.os.{LockMode, OsException}
import oros.regex.{RegexMatch, RegexSpan}
import std.math.numeric.BigInt

private func check(ok: Bool, label: String): Unit {
    if (!ok) { throw IllegalStateException(label) }
}

private func sample(value: DbValue): Int64 {
    match (value) {
        case Integer(number) => number
        case _ => throw DbException(DbFailure.InvalidData)
    }
}

private func values(): Unit {
    let input = [sample(DbValue.Integer(Int64.Max)), sample(DbValue.Integer(Int64.Min))]
    let data = describeIntegers(input) ?? throw IllegalStateException("Lost samples")
    check(data.mean.toString() == "-1/2" && data.median == data.mean, "Inexact midpoint")
    check(input[0] == Int64.Max && input[1] == Int64.Min, "Input reordered")
    let single = describeIntegers([Int64.Min]) ?? throw IllegalStateException("Missing singleton")
    check(single.count == 1 && single.median.toString() == "-9223372036854775808", "Singleton")
    let wide = BigInt.parse("18446744073709551617")
    let signed = Rational(wide, BigInt(-3))
    let reciprocal = Rational(BigInt(-3), wide)
    check((signed * reciprocal).toString() == "1", "Cross-cancellation")
    let zero = Rational(BigInt(0), BigInt(-7))
    check((zero / signed) == zero && zero.denominator == BigInt(1), "Zero quotient")
    check((signed - signed).hashCode() == zero.hashCode(), "Normalized hash")
    try {
        sample(DbValue.Null)
        throw IllegalStateException("SQL NULL became zero")
    } catch (error: DbException) { check(error.reason == DbFailure.InvalidData, "Wrong failure") }
    println("PASS integer rows, extreme median, singleton, wide rational and zero quotient")
}

private func boundaries(): Unit {
    let spans: Array<?RegexSpan> = [Some(RegexSpan(0, 4)), Some(RegexSpan(4, 4)), None]
    let result = RegexMatch("\u{20000}", spans)
    spans[0] = None
    check(result.group(0) == Some("\u{20000}") && result.group(1) == Some("") &&
        result.group(2).isNone(), "Capture ownership")
    try {
        RegexMatch("\u{20000}", [Some(RegexSpan(0, 3))])
        throw IllegalStateException("Accepted partial scalar")
    } catch (_: IllegalArgumentException) { check(result.groupCount == 2, "Group count") }
    check(LockMode.Shared != LockMode.Exclusive, "Lock modes")
    try {
        let _ = OsException(0)
        throw IllegalStateException("Accepted success as errno")
    } catch (_: IllegalArgumentException) { println("PASS UTF-8 captures, lock modes and errno boundary") }
}

main() {
    values()
    boundaries()
}
