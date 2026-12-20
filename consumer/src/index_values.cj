package oros_consumer

import oros.db.DbValue
import oros.numeric.{Rational, describeIntegers}
import oros.regex.{RegexMatch, RegexSpan}
import std.math.numeric.BigInt

// This consumer has no SQLite or PCRE2 provider. Use the same type and lifetime
// boundaries an external driver or regex implementation has to satisfy.
func indexValues(): Unit {
    let spans: Array<?RegexSpan> = [Some(RegexSpan(0, 6)), Some(RegexSpan(0, 3)), None]
    let hit = RegexMatch("猫.cj", spans)
    spans[1] = None
    require(hit.group(1) == Some("猫") && hit.group(2).isNone(), "capture snapshot or optional group")
    let values = [DbValue.Integer(Int64.Max), DbValue.Integer(Int64.Min)]
    let sizes = Array<Int64>(values.size, { i =>
        match (values[i]) {
            case Integer(value) => value
            case _ => throw IllegalStateException("Expected an integer sample")
        }
    })
    let summary = describeIntegers(sizes) ?? throw IllegalStateException("Missing summary")
    let half = Rational(BigInt(2), BigInt(-4))
    require(summary.mean == half && summary.median == half && half.toString() == "-1/2", "exact statistics")
    require(sizes[0] == Int64.Max && sizes[1] == Int64.Min, "sample order changed")
}
