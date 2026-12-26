package oros.regex

import std.unittest.*
import std.unittest.testmacro.*

@Test
func providerOffsetsMustBeCompleteUtf8AndAreSnapshotted(): Unit {
    let offsets: Array<?RegexSpan> = [Some(RegexSpan(0, 3)), Some(RegexSpan(3, 3)), None]
    let result = RegexMatch("猫", offsets)
    offsets[0] = None
    @Expect(result.group(0), Some("猫"))
    @Expect(result.group(1), Some(""))
    @Expect(result.group(2).isNone())
    @ExpectThrows[IndexOutOfBoundsException](result.span(3))
    @ExpectThrows[IllegalArgumentException](RegexMatch("猫", [None]))
    @ExpectThrows[IllegalArgumentException](RegexMatch("猫", [Some(RegexSpan(0, 2))]))
    @ExpectThrows[IllegalArgumentException](RegexMatch("猫", [Some(RegexSpan(1, 3))]))
    @ExpectThrows[IllegalArgumentException](RegexMatch("猫", [Some(RegexSpan(0, 4))]))
    @ExpectThrows[IllegalArgumentException](RegexSpan(2, 1))
}

@Test
func rejectInvalidEngineBudgets(): Unit {
    @ExpectThrows[IllegalArgumentException](RegexLimits(maxPatternBytes: -1))
    @ExpectThrows[IllegalArgumentException](RegexLimits(maxInputBytes: 16777217))
    @ExpectThrows[IllegalArgumentException](RegexLimits(maxGroups: 257))
    @ExpectThrows[IllegalArgumentException](RegexLimits(matchLimit: 0))
    @ExpectThrows[IllegalArgumentException](RegexLimits(depthLimit: 0))
    @ExpectThrows[IllegalArgumentException](RegexLimits(heapKiB: 0))
}
