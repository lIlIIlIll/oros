package oros_linux_pcre2

import oros.regex.{RegexEngine, RegexException, RegexFailure, RegexLimits}
import std.unittest.*
import std.unittest.testmacro.*

@Test
func capturesUseOriginalByteOffsetsAndSurviveClose(): Unit {
    let engine: RegexEngine = Pcre2Engine()
    let program = engine.compile("(猫)(a)?()", limits: RegexLimits())
    let hit = try {
        @Expect(program.fullMatch("α猫").isNone())
        @Expect(program.fullMatch("猫a").isSome())
        @Expect(program.search("α").isNone())
        program.search("α猫") ?? throw IllegalStateException("Expected a match")
    } finally { program.close() }
    program.close()
    @Expect(program.isClosed())
    @ExpectThrows[IllegalStateException](program.search("猫"))
    @Expect(hit.groupCount, 3)
    @Expect(hit.group(0), Some("猫"))
    let first = hit.span(1) ?? throw IllegalStateException("Missing capture")
    @Expect(first.start, 2)
    @Expect(first.end, 5)
    @Expect(hit.group(2).isNone())
    @Expect(hit.group(3), Some(""))
}

@Test
func closedProgramTakesPriorityOverInputBudget(): Unit {
    let program = Pcre2Engine().compile("", limits: RegexLimits(maxInputBytes: 0))
    try {
        @Expect(@AssertThrows[RegexException](program.search("a")).reason, RegexFailure.LimitExceeded)
        @Expect(@AssertThrows[RegexException](program.fullMatch("a")).reason, RegexFailure.LimitExceeded)
    } finally { program.close() }
    @ExpectThrows[IllegalStateException](program.search("a"))
    @ExpectThrows[IllegalStateException](program.fullMatch("a"))
}

@Test
func emptyNulAndAnchoredAlternatives(): Unit {
    let engine = Pcre2Engine()
    let empty = engine.compile("", limits: RegexLimits(maxPatternBytes: 0, maxInputBytes: 0, maxGroups: 0))
    try { @Expect(empty.fullMatch("").isSome()) } finally { empty.close() }
    let program = engine.compile("a|a\u{0}b", limits: RegexLimits())
    try {
        let found = program.fullMatch("a\u{0}b") ?? throw IllegalStateException("Expected full alternative")
        @Expect(found.group(0), Some("a\u{0}b"))
        @Expect(program.fullMatch("a\u{0}bc").isNone())
    } finally { program.close() }
}

@Test
func anchoredMatchRetainsPcreResetAndAbsentTrailingGroups(): Unit {
    let program = Pcre2Engine().compile("a\\Kb|ab(c)?", limits: RegexLimits())
    try {
        let hit = program.fullMatch("ab") ?? throw IllegalStateException("Anchored alternative was discarded")
        @Expect(hit.group(0), Some("b"))
        @Expect(hit.group(1).isNone())
        @Expect(program.fullMatch("xab").isNone())
        @Expect(program.fullMatch("abx").isNone())
    } finally { program.close() }
}

@Test
func heapBudgetIsAnEngineFailureNotAMiss(): Unit {
    let program = Pcre2Engine().compile("(a)+", limits: RegexLimits(heapKiB: 1))
    try {
        let input = String.fromUtf8(Array<Byte>(200, repeat: b'a'))
        let failure = @AssertThrows[RegexException](program.fullMatch(input))
        @Expect(failure.reason, RegexFailure.LimitExceeded)
        @Expect(failure.nativeStatus, -63)
    } finally { program.close() }
}

@Test
func syntaxAndByteBudgetsAreNotMisses(): Unit {
    let engine = Pcre2Engine()
    let error = @AssertThrows[RegexException](engine.compile("猫(", limits: RegexLimits()))
    @Expect(error.reason, RegexFailure.InvalidPattern)
    @Expect(error.offset, Some(4))
    @Expect(error.nativeStatus > 0)
    @ExpectThrows[RegexException](engine.compile("\\C", limits: RegexLimits()))
    let limits = RegexLimits(maxPatternBytes: 3, maxInputBytes: 3, maxGroups: 0)
    @Expect(@AssertThrows[RegexException](engine.compile("猫a", limits: limits)).reason, RegexFailure.LimitExceeded)
    @Expect(@AssertThrows[RegexException](engine.compile("(a)", limits: limits)).reason, RegexFailure.LimitExceeded)
    let exact = engine.compile("猫", limits: limits)
    try {
        @Expect(exact.fullMatch("猫").isSome())
        @Expect(@AssertThrows[RegexException](exact.search("猫a")).reason, RegexFailure.LimitExceeded)
    } finally { exact.close() }
}

@Test
func engineEnforcesWorkAndDepthSeparately(): Unit {
    for ((limits, status) in [(RegexLimits(matchLimit: 1), -47i32), (RegexLimits(depthLimit: 1), -53i32)]) {
        let program = Pcre2Engine().compile("(a)(b)", limits: limits)
        try {
            let failure = @AssertThrows[RegexException](program.fullMatch("ab"))
            @Expect(failure.reason, RegexFailure.LimitExceeded)
            @Expect(failure.nativeStatus, status)
        } finally { program.close() }
    }
}
