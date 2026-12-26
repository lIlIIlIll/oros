package oros.text.parse

import std.unittest.*
import std.unittest.testmacro.*

func problemLabel(problem: ParseProblem): String {
    match (problem) {
        case ParseProblem.Empty => "Empty"
        case ParseProblem.InvalidDigit => "InvalidDigit"
        case ParseProblem.Overflow => "Overflow"
        case ParseProblem.TrailingGarbage => "TrailingGarbage"
        case ParseProblem.OutOfRange => "OutOfRange"
    }
}

func expectParseFailure(text: String, start: Int64, end: Int64, problem: ParseProblem, position: Int64): Unit {
    var seen = false
    try {
        integerLiteral(text, start, end)
    } catch (error: ParseError) {
        seen = true
        @Expect(problemLabel(error.problem), problemLabel(problem))
        @Expect(error.position, position)
    }
    @Expect(seen)
}

@Test
func acceptsTheSdkLiteralForms(): Unit {
    let cases: Array<(String, Int64, Int64, Int64)> = [
        ("-0x8000000000000000", 0, 19, Int64.Min),
        ("0B10_01", 0, 7, 9),
        ("0o17", 0, 4, 15),
        ("00_1", 0, 4, 1),
        ("012", 0, 3, 12),
        ("entry-42", 6, 8, 42),
        ("-9223372036854775808", 0, 20, Int64.Min),
        ("0x7fff_ffff_ffff_ffff", 0, 21, Int64.Max),
        ("000_1", 0, 5, 1)
    ]
    for ((text, start, end, expected) in cases) {
        @Expect(integerLiteral(text, start, end), expected)
    }
}

@Test
func rejectsLexicalAndRangeErrorsAtTheExactByte(): Unit {
    expectParseFailure("-1", -1, 2, ParseProblem.OutOfRange, -1)
    expectParseFailure("123", 0, 4, ParseProblem.OutOfRange, 4)
    expectParseFailure("123", 2, 1, ParseProblem.OutOfRange, 1)
    expectParseFailure("", 0, 0, ParseProblem.Empty, 0)
    expectParseFailure("-", 0, 1, ParseProblem.Empty, 1)
    expectParseFailure("0x", 0, 2, ParseProblem.Empty, 2)
    expectParseFailure("+1", 0, 2, ParseProblem.InvalidDigit, 0)
    expectParseFailure("-+1", 0, 3, ParseProblem.InvalidDigit, 1)
    expectParseFailure("_1", 0, 2, ParseProblem.InvalidDigit, 0)
    expectParseFailure("0_1", 0, 3, ParseProblem.InvalidDigit, 1)
    expectParseFailure("1__2", 0, 4, ParseProblem.InvalidDigit, 1)
    expectParseFailure("1_", 0, 2, ParseProblem.InvalidDigit, 1)
    expectParseFailure("0x_1", 0, 4, ParseProblem.InvalidDigit, 2)
    expectParseFailure("0x1_", 0, 4, ParseProblem.InvalidDigit, 3)
    expectParseFailure("0b2", 0, 3, ParseProblem.InvalidDigit, 2)
    expectParseFailure("0o8", 0, 3, ParseProblem.InvalidDigit, 2)
    expectParseFailure("0x+1", 0, 4, ParseProblem.InvalidDigit, 2)
    expectParseFailure("00x1", 0, 4, ParseProblem.TrailingGarbage, 2)
    expectParseFailure("12x", 0, 3, ParseProblem.TrailingGarbage, 2)
    expectParseFailure(" 1", 0, 2, ParseProblem.InvalidDigit, 0)
    expectParseFailure("1 ", 0, 2, ParseProblem.TrailingGarbage, 1)
    expectParseFailure("0d10", 0, 4, ParseProblem.InvalidDigit, 1)
    expectParseFailure("9223372036854775808", 0, 19, ParseProblem.Overflow, 18)
    expectParseFailure("-9223372036854775809", 0, 20, ParseProblem.Overflow, 19)
    expectParseFailure("0x8000000000000000", 0, 18, ParseProblem.Overflow, 17)
    expectParseFailure("-0x8000000000000001", 0, 19, ParseProblem.Overflow, 18)
}

@Test
func keepsPrefixParserBehaviorUnchanged(): Unit {
    let parsed = integer("+12x")
    @Expect(parsed.value, 12)
    @Expect(parsed.next, 3)
}
