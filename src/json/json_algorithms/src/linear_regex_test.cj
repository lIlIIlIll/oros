/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.*

import std.unittest.*
import std.unittest.testmacro.*

@Test
class LinearRegexTest {
    @TestCase
    func literalsChoicesClassesAndBoundsUseFullUnicodeInput(): Unit {
        @Expect(matches("^(?:cat|dog)s?$", "cats"))
        @Expect(matches("^[A-Z]{2}\\d{2}$", "CJ01"))
        @Expect(!matches("^[A-Z]{2}\\d{2}$", "Cj01"))
        @Expect(matches("^\\p{Letter}+\\p{digit}*$", "仓颉１２"))
        @Expect(matches("^🐲*$", "🐲🐲"))
        @Expect(matches("^\\uD83D\\uDC32$", "🐲"))
    }

    @TestCase
    func searchFullAnchorsDotsEscapesAndEmptyClassesHaveDeterministicSemantics(): Unit {
        @Expect(matches("a.b", "xxa中byy"))
        @Expect(!matches("a.b", "a\nb"))
        @Expect(matches("a\\[.c", "a[xc"))
        @Expect(matches("\\bjson\\b", "safe json value"))
        @Expect(!matches("[]", "x"))
        @Expect(matches("[^]", "\n"))

        let fullBudget = LinearRegexBudget(10000, "regex test steps")
        let full = LinearRegex.compile("a.b", fullBudget)
        @Expect(full.find("a中b", fullBudget, full: true))
        @Expect(!full.find("xa中b", fullBudget, full: true))
    }

    @TestCase
    func iRegexpDotIncludesUnicodeLineSeparatorsButNotCrOrLf(): Unit {
        @Expect(!matches(".", "\u{2028}"))
        @Expect(!matches(".", "\u{2029}"))

        let budget = LinearRegexBudget(10000, "regex test steps")
        let regex = LinearRegex.compile(".", budget, iRegexp: true)
        @Expect(regex.find("\u{2028}", budget, full: true))
        @Expect(regex.find("\u{2029}", budget, full: true))
        @Expect(!regex.find("\r", budget, full: true))
        @Expect(!regex.find("\n", budget, full: true))
    }

    @TestCase
    func nonRegularFeaturesFailClosedAtCompilation(): Unit {
        @Expect(@AssertThrows[JsonException](compile("(a)\\1")).code, "invalid_regex")
        @Expect(@AssertThrows[JsonException](compile("(?=a)")).code, "invalid_regex")
        @Expect(@AssertThrows[JsonException](compile("(?<=a)")).code, "invalid_regex")
    }

    @TestCase
    func nestedQuantifiersConsumeLinearStateBudgetInsteadOfBacktracking(): Unit {
        let budget = LinearRegexBudget(200, "regex test steps")
        let regex = LinearRegex.compile("^(a+)+$", budget)
        budget.reset()
        let value = StringBuilder()
        for (_ in 0..1000) { value.append("a") }
        value.append("X")
        @Expect(@AssertThrows[JsonException](regex.find(value.toString(), budget)).code,
            "work_limit_exceeded")
    }

    @TestCase
    func nullableCyclesAndBoundariesSurviveFrontierReuse(): Unit {
        @Expect(matches("", ""))
        @Expect(matches("^(?:(?:a?|b*)*)*$", "aabbabba"))
        @Expect(!matches("^(?:|a)*$", "aa中"))
        @Expect(matches("🐲\\bword\\b中$", "🐲word中"))
        @Expect(matches("\\B$", "e\u{301}"))
        @Expect(!matches("^..$", "\r\n"))
        @Expect(matches("$", "😃"))
    }

    @TestCase
    func exactClosureAndTransitionChargesOnSharedMachine(): Unit {
        let regex = compile("a")
        // Search visits the start, consumes a, visits Accept and reinjects start.
        for (limit in [5, 4]) {
            @Expect(regex.find("a", LinearRegexBudget(limit, "match")))
        }
        let exhausted = @AssertThrows[JsonException](regex.find("a", LinearRegexBudget(3, "match")))
        @Expect(exhausted.code, "work_limit_exceeded")
        @Expect(regex.find("a", LinearRegexBudget(3, "match"), full: true))
        @Expect(@AssertThrows[JsonException](LinearRegex.compile("a", LinearRegexBudget(1, "compile"))).code,
            "work_limit_exceeded")
    }

    @TestCase
    func boundedTablesAgreeWithNfaAcrossNullableAndOverlappingAlternatives(): Unit {
        let patterns = ["^$", "^a*$", "^(?:a?|b*)*$", "^(?:a|ab|ba)+$", "^[a-c]{1,4}$",
            "^(?:[a-b]{3})*(?:[a-b]!|[a-b]{2}!!)?$", "^(?:a|)[b-c]?$"]
        for (pattern in patterns) {
            let nfa = compile(pattern)
            let planned = nfa.forSchema(10000)
            for (prefix in ["", "a", "b", "ab", "aaa", "aba", "ababab"]) {
                for (suffix in ["", "a", "b", "c", "!", "!!", "\r", "\n", "\u{2028}", "中", "🐲"]) {
                    let text = prefix + suffix
                    let expected = nfa.find(text, LinearRegexBudget(10000, "nfa"))
                    @Expect(planned.find(text, LinearRegexBudget(text.size + 1, "table")), expected)
                }
            }
        }
    }

    @TestCase
    func tableChargesStartAndEachAttemptAndFallsBackBeforeExecution(): Unit {
        let regex = compile("^a{15}$").forSchema(10000)
        let text = "aaaaaaaaaaaaaaa"
        @Expect(regex.find(text, LinearRegexBudget(16, "exact")))
        @Expect(!regex.find(text + "!", LinearRegexBudget(17, "last")))
        @Expect(@AssertThrows[JsonException](regex.find(text, LinearRegexBudget(15, "short"))).code,
            "work_limit_exceeded")
        @Expect(!regex.find("中", LinearRegexBudget(2, "dead")))
        @Expect(regex.find(text, LinearRegexBudget(16, "recovered")))

        // The 17th subset cannot be represented. A partial table would lose a valid match.
        let overflow = compile("^a{16}$").forSchema(10000)
        @Expect(overflow.find(text + "a", LinearRegexBudget(10000, "fallback")))
        @Expect(@AssertThrows[JsonException](overflow.find(text + "a", LinearRegexBudget(17, "nfa"))).code,
            "work_limit_exceeded")
        let tiny = compile("^a+$").forSchema(1)
        @Expect(@AssertThrows[JsonException](tiny.find("a", LinearRegexBudget(2, "nfa"))).code,
            "work_limit_exceeded")
    }

    @TestCase
    func asciiRangeAndStateCapsNeverTruncateTheLanguage(): Unit {
        let eight = compile("^[abcdefgh]$").forSchema(10000)
        @Expect(eight.find("h", LinearRegexBudget(2, "table")))
        let nine = compile("^[abcdefghi]$").forSchema(10000)
        @Expect(nine.find("i", LinearRegexBudget(100, "fallback")))
        @Expect(@AssertThrows[JsonException](nine.find("i", LinearRegexBudget(2, "nfa"))).code,
            "work_limit_exceeded")
        // 14 literals, 13 splits, two star states, two anchors and Accept.
        let loop = "^(?:a|b|c|d|e|f|g|h|i|j|k|l|m|n)*"
        @Expect(compile(loop + "$").forSchema(10000).find("n", LinearRegexBudget(2, "table")))
        let large = compile(loop + "z$").forSchema(10000)
        @Expect(large.find("nz", LinearRegexBudget(1000, "fallback")))
        @Expect(@AssertThrows[JsonException](large.find("nz", LinearRegexBudget(3, "nfa"))).code,
            "work_limit_exceeded")
    }

    @TestCase
    func schemaTableCapCountsDistinctPatternsAcrossTheGraph(): Unit {
        for (count in [64, 65]) {
            let builder = StringBuilder()
            builder.append("{\"allOf\":[{\"pattern\":\"^a$\"}")
            for (i in 1..count) { builder.append(",{\"pattern\":\"^x${i}$\"}") }
            builder.append(",{\"pattern\":\"^a$\"}]}")
            let schema = JsonSchema.parse(builder.toString(),
                config: JsonSchemaConfig(limits: JsonSchemaLimits(maxRegexSteps: 1000000)))
            let regex = schema.compiledRegex("^a$").getOrThrow()
            if (count == 64) {
                @Expect(regex.find("a", LinearRegexBudget(2, "table")))
            } else {
                @Expect(@AssertThrows[JsonException](regex.find("a", LinearRegexBudget(2, "nfa"))).code,
                    "work_limit_exceeded")
            }
        }
    }

    @TestCase
    func unsupportedAssertionsAndAlphabetsKeepSearchSemantics(): Unit {
        for ((pattern, text) in [("^a|b$", "xb"), ("^a|b$", "ax"), ("^a$|b", "xbx"),
            ("^中+$", "中中"), ("^[^a]$", "🐲"), ("^\\babc\\b$", "abc"), ("^.$", "🐲"),
            ("^(?:a$|b)c$", "ac"), ("^a^b$", "ab"), ("^a{32}$", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")]) {
            let nfa = compile(pattern)
            let first = LinearRegexBudget(10000, "reference")
            let second = LinearRegexBudget(10000, "schema")
            @Expect(nfa.forSchema(10000).find(text, second), nfa.find(text, first))
            @Expect(second.remaining, first.remaining)
        }
    }

    @TestCase
    func referenceChecksRemainSyntaxOnlyAndResolveForwardGroups(): Unit {
        for (pattern in ["\\1(a)", "(?:x)(a)\\1", "\\k<n>(?<n>a)", "(?<n>a)\\k<n>"]) {
            @Expect(LinearRegex.validateEcmaSyntax(pattern, LinearRegexBudget(1000, "syntax")))
            @Expect(@AssertThrows[JsonException](compile(pattern)).code, "invalid_regex")
        }
        for (pattern in ["(?:x)\\1", "(a)\\2", "(?<a>x)\\k<b>", "(?<a>x)(?<a>y)"]) {
            @Expect(!LinearRegex.validateEcmaSyntax(pattern, LinearRegexBudget(1000, "syntax")))
        }
    }

    @TestCase
    func alternationAndOptionalExitsAllReachTheSameSuffix(): Unit {
        let regex = compile("^(?:a?|b*|cd|(?:e|f)?|)z$")
        for (prefix in ["", "a", "b", "bbb", "cd", "e", "f"]) {
            @Expect(regex.find(prefix + "z", LinearRegexBudget(1000, "suffix")))
            @Expect(!regex.find(prefix, LinearRegexBudget(1000, "suffix")))
        }
        @Expect(!regex.find("aez", LinearRegexBudget(1000, "suffix")))
        @Expect(matches("^(?:ab|cd?)*x$", "abcabcdx"))
    }

    @TestCase
    func tablePreservesOverlappingRangesHolesAndAsciiEndpoints(): Unit {
        let nfa = compile("^(?:[a-db-fx-z]0|[d-h]1|[\\x00\\x7f]2)$")
        let plan = nfa.forSchema(10000)
        for (symbol in 0..128) {
            let first = Rune(UInt32(symbol)).toString()
            for (suffix in ["0", "1", "2"]) {
                let value = first + suffix
                @Expect(plan.find(value, LinearRegexBudget(3, "table")),
                    nfa.find(value, LinearRegexBudget(1000, "nfa")))
            }
        }
    }

    private func matches(pattern: String, value: String): Bool {
        let budget = LinearRegexBudget(10000, "regex test steps")
        LinearRegex.compile(pattern, budget).find(value, budget)
    }

    private func compile(pattern: String): LinearRegex {
        LinearRegex.compile(pattern, LinearRegexBudget(10000, "regex test steps"))
    }
}
