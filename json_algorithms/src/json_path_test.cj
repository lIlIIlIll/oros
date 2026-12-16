/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.*

import std.unittest.*
import std.unittest.testmacro.*

@Test
class JsonPathTest {
    private let store = JsonNode.parse("""
    {"store":{"book":[{"title":"A","price":8},{"title":"B","price":12}],"bicycle":{"price":19}},"odd key":1}
    """)

    @TestCase
    func nameIndexWildcardAndNormalizedPaths(): Unit {
        let title = JsonPath.parse("$.store.book[0].title").first(store).getOrThrow()
        @Expect(title.value.asString(), "A")
        @Expect(title.normalizedPath, "$['store']['book'][0]['title']")
        @Expect(JsonPath.parse("$['odd key']").first(store).getOrThrow().value.asInt64(), 1)
        @Expect(JsonPath.parse("$.store.*").collect(store).size, 2)
    }

    @TestCase
    func unicodeQuotedNamesRoundTripThroughNormalizedPaths(): Unit {
        let root = JsonObject().put("é", JsonNode.int64(7)).put("é中🌿'\"\\尾", JsonNode.int64(8))
        @Expect(JsonPath.parse("$['é']").first(root).getOrThrow().value.asInt64(), 7)
        let matched = JsonPath.parse("$[\"é中🌿'\\\"\\\\尾\"]").first(root).getOrThrow()
        @Expect(matched.value.asInt64(), 8)
        @Expect(matched.normalizedPath, "$['é中🌿\\'\"\\\\尾']")
        @Expect(JsonPath.parse(matched.normalizedPath).first(root).getOrThrow().value.asInt64(), 8)
    }

    @TestCase
    func unionSliceNegativeIndexAndDescendant(): Unit {
        let books = JsonPath.parse("$.store.book[0,1]").collectValues(store)
        @Expect(books.size, 2)
        @Expect(JsonPath.parse("$.store.book[-1].title").first(store).getOrThrow().value.asString(), "B")
        @Expect(JsonPath.parse("$.store.book[::-1].title").collectValues(store)[0].asString(), "B")
        @Expect(JsonPath.parse("$..price").collectValues(store).size, 3)
    }

    @TestCase
    func invalidSyntaxIsRejectedAndZeroStepSelectsNothing(): Unit {
        @Expect(@AssertThrows[JsonException](JsonPath.parse("store.book")).code, "invalid_json_path")
        @Expect(JsonPath.parse("$[::0]").collectValues(store).size, 0)
        @Expect(@AssertThrows[JsonException](JsonPath.parse("$[]")).code, "invalid_json_path")
        @Expect(@AssertThrows[JsonException](JsonPath.parse("$[0,]")).code, "invalid_json_path")
        @Expect(@AssertThrows[JsonException](JsonPath.parse("$.1")).code, "invalid_json_path")
        @Expect(@AssertThrows[JsonException](JsonPath.parse("$.&")).code, "invalid_json_path")
    }

    @TestCase
    func rejectsSingleDotBeforeBracketSelection(): Unit {
        for ((expression, offset) in [("$.[0]", 2), ("$[? @.[0]]", 6)]) {
            let error = @AssertThrows[JsonException](JsonPath.parse(expression))
            @Expect(error.code, "invalid_json_path")
            @Expect(error.location.getOrThrow().byteOffset, offset)
        }

        let root = JsonNode.parse("[11,[22]]")
        let direct = JsonPath.parse("$[0]").collect(root)
        @Assert(direct.size, 1)
        @Expect(direct[0].normalizedPath, "$[0]")
        @Expect(direct[0].value.asInt64(), 11)
        let descendants = JsonPath.parse("$..[0]").collect(root)
        @Assert(descendants.size, 2)
        @Expect(descendants[0].normalizedPath, "$[0]")
        @Expect(descendants[0].value.asInt64(), 11)
        @Expect(descendants[1].normalizedPath, "$[1][0]")
        @Expect(descendants[1].value.asInt64(), 22)
    }

    @TestCase
    func malformedQuotedSelectorReportsJsonPathErrorAtOriginalByteOffset(): Unit {
        for (expression in ["$.é['x\\q']", "$.é[\"x\\q\"]", "$.é['x\\uD800']"]) {
            let error = @AssertThrows[JsonException](JsonPath.parse(expression))
            @Expect(error.code, "invalid_json_path")
            @Expect(error.location.getOrThrow().byteOffset, 5)
        }
    }

    @TestCase
    func filterSubqueryErrorsUseOriginalExpressionByteOffsets(): Unit {
        for ((expression, expected) in [
            ("$['é'][?  @['坏\\q']]", 13),
            ("$['é'][?  ((@.keep && ! ( @.组[? ( @['坏\\q'] == 0 )] ))) ]", 39),
            ("$['é'][? count(  @.组[? @.1] ) > 0]", 28)
        ]) {
            let error = @AssertThrows[JsonException](JsonPath.parse(expression))
            @Expect(error.code, "invalid_json_path")
            @Expect(error.location.getOrThrow().byteOffset, expected)
        }
    }

    @TestCase
    func runtimeSubqueryParseBudgetUsesOriginalExpressionByteOffset(): Unit {
        let path = JsonPath.parse("$['é'][? match( @.name,  value(@.patterns[? @ == 'ok']) )]")
        let root = JsonNode.parse("{\"é\":[{\"name\":\"ok\",\"patterns\":[\"ok\"]}]}")
        let limits = JsonPathLimits(maxFilterExpressionBytes: 8)
        let error = @AssertThrows[JsonException](path.collectValues(root, limits: limits))
        @Expect(error.code, "invalid_json_path")
        @Expect(error.location.getOrThrow().byteOffset, 45)
        let matches = path.collectValues(root, limits: JsonPathLimits(maxFilterExpressionBytes: 9))
        @Assert(matches.size, 1)
        @Expect(matches[0].member("name").getOrThrow().asString(), "ok")
    }

    @TestCase
    func filtersSupportExistenceComparisonLogicAndFunctions(): Unit {
        @Expect(JsonPath.parse("$.store.book[?@.price < 10].title").first(store).getOrThrow().value.asString(), "A")
        @Expect(JsonPath.parse("$.store.book[?(@.price >= 10 && @.title == 'B')]").collectValues(store).size, 1)
        @Expect(JsonPath.parse("$.store.book[?length(@.title) == 1]").collectValues(store).size, 2)
        @Expect(JsonPath.parse("$.store.book[?match(@.title, '^[AB]$')]").collectValues(store).size, 2)
        @Expect(JsonPath.parse("$.store.book[?match(@.title, '^Z$')]").collectValues(store).size, 0)
        @Expect(JsonPath.parse("$.store.book[?!@.missing]").collectValues(store).size, 2)
    }

    @TestCase
    func unicodeFilterSubqueriesKeepQuotedNamesAndWhitespace(): Unit {
        let root = Json.parseDocument("""
        [{"é 中":"值 🌿","id":7},{"é中":"值 🌿","id":8},{"é 中":"值🌿","id":9}]
        """)
        for (expression in ["$[?@ [ 'é 中' ] == '值 🌿'].id", "$[?@ [ \"é 中\" ] == \"值 🌿\"].id"]) {
            let values = JsonPath.parse(expression).collectValues(root)
            @Assert(values.size, 1)
            @Expect(values[0].asInt64(), 7)
        }
    }

    @TestCase
    func unicodeFilterSubqueriesKeepUnquotedNames(): Unit {
        let root = JsonNode.parse("[{\"é\":7},{\"é\":8}]")
        let values = JsonPath.parse("$[?@ .é == 7].é").collectValues(root)
        @Assert(values.size, 1)
        @Expect(values[0].asInt64(), 7)
    }

    @TestCase
    func nestedRelativeFiltersKeepTheOriginalDocumentRoot(): Unit {
        let text = """
        {"limit":5,"groups":[{"limit":100,"values":[1,10]},{"limit":0,"values":[4,5]}]}
        """
        let path = JsonPath.parse("$.groups[?count(@.values[?@ > $.limit]) > 0]")
        let limits = JsonPathLimits(maxMatches: 1)
        let matches = path.collect(JsonNode.parse(text), limits: limits)
        @Assert(matches.size, 1)
        @Expect(matches[0].normalizedPath, "$['groups'][0]")
        let values = path.collectValues(Json.parseDocument(text), limits: limits)
        @Assert(values.size, 1)
        @Expect(values[0].member("limit").getOrThrow().asInt64(), 100)
    }

    @TestCase
    func regexFunctionsUseTheConfiguredLinearWorkBudget(): Unit {
        let path = JsonPath.parse("$.store.book[?match(@.title, '^[AB]$')]")
        let error = @AssertThrows[JsonException](path.collectValues(store,
            limits: JsonPathLimits(maxRegexSteps: 1)))
        @Expect(error.code, "work_limit_exceeded")
    }

    @TestCase
    func malformedRegexOperandsAreRejectedBeforeEvaluation(): Unit {
        for ((expression, offset) in [
            ("$[?match(@, @.)]", 14),
            ("$['é'][? search(@.x, value(@.))]", 30),
            ("$[?match(value(@.), 'x')]", 17),
            ("$[?length(value(@.)) == 0]", 18)
        ]) {
            let error = @AssertThrows[JsonException](JsonPath.parse(expression))
            @Expect(error.code, "invalid_json_path")
            @Expect(error.location.getOrThrow().byteOffset, offset)
        }
    }

    @TestCase
    func regexArgumentsRequireValuesOrSingularQueries(): Unit {
        for (expression in [
            "$[?match(@.names[*], 'a')]",
            "$[?search('a', @.patterns[*])]",
            "$[?match(@,)]",
            "$[?search(@, match(@, 'a'))]"
        ]) {
            @Expect(@AssertThrows[JsonException](JsonPath.parse(expression)).code, "invalid_json_path")
        }
        let root = JsonNode.parse("""
        [{"names":["alpha"],"patterns":["^a"],"id":1},{"names":["alpha","alpha"],"patterns":["^a"],"id":2}]
        """)
        let matches = JsonPath.parse("$[?search(value(@.names[*]), value(@.patterns[*]))].id").collectValues(root)
        @Assert(matches.size, 1)
        @Expect(matches[0].asInt64(), 1)
        @Expect(JsonPath.parse("$[?match('a', '[')]").collectValues(root).isEmpty(), true)
        @Expect(JsonPath.parse("$[?match('a', 1)]").collectValues(root).isEmpty(), true)
    }

    @TestCase
    func recursiveFunctionArgumentsUseFilterDepthBudget(): Unit {
        let expression = "$[?length(value(@.names[*])) == 1].id"
        let rejected = @AssertThrows[JsonException](JsonPath.parse(expression, limits: JsonPathLimits(maxFilterDepth: 1)))
        @Expect(rejected.code, "invalid_json_path")
        let path = JsonPath.parse(expression, limits: JsonPathLimits(maxFilterDepth: 2))
        let root = JsonNode.parse("[{\"names\":[\"a\"],\"id\":7},{\"names\":[\"ab\"],\"id\":8}]")
        let matches = path.collectValues(root)
        @Assert(matches.size, 1)
        @Expect(matches[0].asInt64(), 7)
    }

    @TestCase
    func singularQueriesUseParsedSelectorsInsteadOfQuotedPunctuation(): Unit {
        let punctuation = JsonNode.parse("""
        {"items":[{"a,b":"x","a:b":"y","*":1,"?..":2}]}
        """)
        @Expect(JsonPath.parse("$.items[?length(@['a,b']) == 1]").collectValues(punctuation).size, 1)
        @Expect(JsonPath.parse("$.items[?length(@['a:b']) == 1]").collectValues(punctuation).size, 1)
        @Expect(JsonPath.parse("$.items[?@['*'] == 1]").collectValues(punctuation).size, 1)
        @Expect(JsonPath.parse("$.items[?@['?..'] == 2]").collectValues(punctuation).size, 1)
        @Expect(@AssertThrows[JsonException](JsonPath.parse("$.items[?length(@[*]) == 1]")).code,
            "invalid_json_path")
        @Expect(@AssertThrows[JsonException](JsonPath.parse("$.items[?length(@[0,1]) == 1]")).code,
            "invalid_json_path")
        @Expect(@AssertThrows[JsonException](JsonPath.parse("$.items[?length(@[0:1]) == 1]")).code,
            "invalid_json_path")
    }

    @TestCase
    func singularFunctionQueriesAllowWhitespaceBetweenSelectors(): Unit {
        let nested = JsonNode.parse("""
        [{"a":{"b":"foo"}},{}]
        """)
        @Expect(JsonPath.parse("$[?length(@ .a .b) == 3]").collectValues(nested).size, 1)
        @Expect(JsonPath.parse("$[?length(@\n.a\n.b) == 3]").collectValues(nested).size, 1)
        @Expect(JsonPath.parse("$[?length(@\t.a\t.b) == 3]").collectValues(nested).size, 1)
        @Expect(JsonPath.parse("$[?length(@\r.a\r.b) == 3]").collectValues(nested).size, 1)
    }

    @TestCase
    func subqueryWhitespaceNeverJoinsNameOrIndexTokens(): Unit {
        for (expression in ["$[?@.a b]", "$[?@.a b == 1]", "$[?count(@.a \tb) == 1]", "$[?@[1 2]]"]) {
            @Expect(@AssertThrows[JsonException](JsonPath.parse(expression)).code, "invalid_json_path")
        }
        let values = JsonNode.parse("[{\"a\":{\"b\":7}},{\"ab\":7}]")
        let matches = JsonPath.parse("$[?@ .a \n.b == 7] .a .b").collectValues(values)
        @Assert(matches.size, 1)
        @Expect(matches[0].asInt64(), 7)
    }

    @TestCase
    func singleQuotedFilterLiteralMustEndAtItsClosingQuote(): Unit {
        for (expression in ["$[?@ == 'x'z]", "$[?@ == 'x' 'z']", "$[?length('x'z) == 2]", "$[?match(@, 'x'z)]"]) {
            @Expect(@AssertThrows[JsonException](JsonPath.parse(expression)).code, "invalid_json_path")
        }
        let values = JsonNode.parse("[\"x'z\",\"x\",\"é\"]")
        let matches = JsonPath.parse("$[?@ == 'x\\'z' ]").collectValues(values)
        @Assert(matches.size, 1)
        @Expect(matches[0].asString(), "x'z")
    }

    @TestCase
    func cursorIsLazyAndFirstStopsAfterTheFirstMatch(): Unit {
        let values = JsonNode.parse("[1,2,3]")
        let path = JsonPath.parse("$[*]")
        let untouched = path.matches(values,
            limits: JsonPathLimits(maxVisitedNodes: 1, maxMatches: 1))
        let budgetError = @AssertThrows[JsonException](untouched.next())
        @Expect(budgetError.code, "work_limit_exceeded")

        let first = path.first(values,
            limits: JsonPathLimits(maxVisitedNodes: 2, maxMatches: 1)).getOrThrow()
        @Expect(first.value.asInt64(), 1)
        @Expect(first.normalizedPath, "$[0]")

        let cursor = path.matches(values)
        @Expect(cursor.next().getOrThrow().value.asInt64(), 1)
        @Expect(cursor.next().getOrThrow().value.asInt64(), 2)
        @Expect(cursor.next().getOrThrow().value.asInt64(), 3)
        @Expect(cursor.next().isNone())
    }

    @TestCase
    func filterExpressionsExceedingParseBudgetsAreRejected(): Unit {
        // F1: a 3000-term logical chain must be rejected at parse time
        // instead of being accepted and evaluating unbounded work.
        var longChain = "$[?1==1"
        for (_ in 0..3000) { longChain += "&&1==1" }
        longChain += "]"
        @Expect(@AssertThrows[JsonException](JsonPath.parse(longChain)).code, "invalid_json_path")

        // F1: an oversized filter expression exceeds the byte budget.
        var padding = "$[?@.x == '"
        for (_ in 0..5000) { padding += "a" }
        padding += "']"
        @Expect(@AssertThrows[JsonException](JsonPath.parse(padding)).code, "invalid_json_path")

        // Explicit budgets are raisable: the same oversized expression
        // parses once the byte budget is lifted, and the relaxed parse
        // stays recursion-free (byte budget only, shallow expression).
        let relaxed = JsonPathLimits(maxFilterExpressionBytes: 0)
        let parsed = JsonPath.parse(padding, limits: relaxed)
        @Expect(parsed.isSingular(), false)
    }

    @TestCase
    func filterNegationRequiresGroupingForComparisonsAndNestedNegation(): Unit {
        for (invalid in ["$[?!@.price < 10]", "$[?!!@.price]", "$[?! !@.price]"]) {
            @Expect(@AssertThrows[JsonException](JsonPath.parse(invalid)).code, "invalid_json_path")
        }
        let root = JsonNode.parse("""
        [{"price":5,"id":1},{"price":15,"id":2},{"id":3}]
        """)
        let comparison = JsonPath.parse("$[?!(@.price < 10)].id").collectValues(root)
        @Assert(comparison.size, 2)
        @Expect(comparison[0].asInt64(), 2)
        @Expect(comparison[1].asInt64(), 3)
        let existence = JsonPath.parse("$[?!@.price].id").collectValues(root)
        @Assert(existence.size, 1)
        @Expect(existence[0].asInt64(), 3)
        @Expect(JsonPath.parse("$[?@.price != 5]").collectValues(root).size, 2)
        @Expect(JsonPath.parse("$[?!match('x', 'y')]").collectValues(root).size, 3)
    }

    @TestCase
    func groupedFilterNegationUsesDepthBudget(): Unit {
        let expression = "$[?!(!(@.a))].id"
        let rejected = @AssertThrows[JsonException](JsonPath.parse(expression, limits: JsonPathLimits(maxFilterDepth: 2)))
        @Expect(rejected.code, "invalid_json_path")
        @Expect(rejected.message.contains("2-level parse depth budget"), true)
        let path = JsonPath.parse(expression, limits: JsonPathLimits(maxFilterDepth: 3))
        let matches = path.collectValues(JsonNode.parse("""
        [{"a":null,"id":1},{"id":2}]
        """))
        @Assert(matches.size, 1)
        @Expect(matches[0].asInt64(), 1)
    }

    @TestCase
    func incompleteFilterQueriesAreRejectedAtParseTime(): Unit {
        // F2: syntax errors inside logical atoms previously surfaced only
        // during execution on matching data.
        let invalidExpressions = ["$[?@..]", "$[?@ foo]", "$[?count(@..)>0]", "$[?@.]"]
        for (invalid in invalidExpressions) {
            @Expect(@AssertThrows[JsonException](JsonPath.parse(invalid)).code, "invalid_json_path")
        }
    }

    @TestCase
    func filterOperationBudgetBoundsTotalLogicalWork(): Unit {
        var chain = "$.store.book[?1==1"
        for (_ in 0..40) { chain += "&&1==1" }
        chain += "]"
        let path = JsonPath.parse(chain,
            limits: JsonPathLimits(maxFilterOperators: 100))
        let error = @AssertThrows[JsonException](path.collectValues(store,
            limits: JsonPathLimits(maxFilterOperations: 10)))
        @Expect(error.code, "work_limit_exceeded")
    }

    @TestCase
    func descendantEnumeratesChildrenLazilyUnderTheVisitBudget(): Unit {
        // A descendant walk over a wide container must be rejected on the
        // prefix its visit budget allows, not after the whole container has
        // already been read and queued.
        let probe = WidePathProbe()
        let error = @AssertThrows[JsonException](JsonPath.parse("$..a").collectValues(
            probe, limits: JsonPathLimits(maxVisitedNodes: 4)))
        @Expect(error.code, "work_limit_exceeded")
        @Expect(probe.childReads, 3)
    }

    @TestCase
    func filterSubqueriesDoNotSpendTheOuterMatchBudget(): Unit {
        // A subquery's internal matches are filter work, not results. With a
        // single outer slot, a query that yields exactly one final match must
        // still succeed even though the filter enumerated several candidates.
        let root = JsonNode.parse("[{\"a\":[1,2,3]}]")
        let path = JsonPath.parse("$[?count(@.a[*]) == 3].a[0]")
        let matched = path.collectValues(root, limits: JsonPathLimits(maxMatches: 1))
        @Expect(matched.size, 1)
        @Expect(matched[0].asInt64(), 1)
        // The outer match limit still applies to real results.
        let many = @AssertThrows[JsonException](JsonPath.parse("$[*]").collectValues(
            JsonNode.parse("[1,2]"), limits: JsonPathLimits(maxMatches: 1)))
        @Expect(many.code, "work_limit_exceeded")
    }

    @TestCase
    func controlCharactersInNamesEscapeInNormalizedPaths(): Unit {
        // RFC 9535 section 2.7: control characters cannot appear literally in
        // a normalized path. The emitted path must parse back to the same
        // member name instead of failing on the raw byte.
        let root = JsonNode.parse("{\"a\\u0000b\\u0007c\":1,\"tab\\there\":2}")
        let matched = JsonPath.parse("$[*]").collect(root)
        @Expect(matched.size, 2)
        @Expect(matched[0].normalizedPath, "$['a\\u0000b\\u0007c']")
        @Expect(matched[1].normalizedPath, "$['tab\\there']")
        // Round trip: the normalized path selects the same value.
        let roundTrip = JsonPath.parse(matched[0].normalizedPath).collectValues(root)
        @Expect(roundTrip.size, 1)
        @Expect(roundTrip[0].asInt64(), 1)
        let tab = JsonPath.parse(matched[1].normalizedPath).collectValues(root)
        @Expect(tab[0].asInt64(), 2)
    }

    @TestCase
    func nameAndIndexSubqueryReadsConsumeTheVisitBudget(): Unit {
        // A final name/index selector reads a child; unlike wildcard and slice
        // it must charge that read so a union of repeated lookups cannot scale
        // without consuming visit budget.
        let nested = JsonNode.parse("[[7]]")
        @Expect(@AssertThrows[JsonException](JsonPath.parse("$[?count(@[0,0,0]) == 3]").collectValues(
            nested, limits: JsonPathLimits(maxVisitedNodes: 3, maxMatches: 0))).code,
            "work_limit_exceeded")
        let objectNested = JsonNode.parse("{\"a\":{\"k\":1}}")
        @Expect(@AssertThrows[JsonException](JsonPath.parse("$[?count(@['k','k','k']) == 3]").collectValues(
            objectNested, limits: JsonPathLimits(maxVisitedNodes: 3, maxMatches: 0))).code,
            "work_limit_exceeded")
        // A single lookup still succeeds within the same budget shape.
        @Expect(JsonPath.parse("$[?count(@[0]) == 1]").collectValues(
            JsonNode.parse("[[7]]"), limits: JsonPathLimits(maxVisitedNodes: 4, maxMatches: 1)).size, 1)
    }

    @TestCase
    func strictOrderingDoesNotWalkUnorderedStructures(): Unit {
        // RFC 9535 lets ordering compare only numbers and strings; arrays must
        // not be descended just to discover they are unordered.
        let root = JsonNode.parse("[[1]]")
        @Expect(JsonPath.parse("$[?@ < $[0]]").collectValues(root,
            limits: JsonPathLimits(maxFilterOperations: 1)).size, 0)
        @Expect(JsonPath.parse("$[?@ > $[0]]").collectValues(root,
            limits: JsonPathLimits(maxFilterOperations: 1)).size, 0)
    }

    @TestCase
    func unlimitedPathBudgetsAreHonouredByStructuralEquality(): Unit {
        // `JsonPathLimits.unlimited` promises every budget is off; the
        // comparator must not impose its own depth cap.
        var left: JsonNode = JsonNode.int64(1)
        for (_ in 0..300) { left = JsonNode.array([left]) }
        // Build two independent deep chains; deepCopy would hit its own
        // 256-level operation bound before the comparison runs.
        var first: JsonNode = JsonNode.int64(1)
        var second: JsonNode = JsonNode.int64(1)
        for (_ in 0..300) {
            first = JsonNode.array([first])
            second = JsonNode.array([second])
        }
        let objectValue = JsonObject()
        objectValue.put("a", first)
        objectValue.put("b", second)
        let tree = JsonArray()
        tree.add(objectValue)
        @Expect(JsonPath.parse("$[?@.a == @.b]").collectValues(tree,
            limits: JsonPathLimits.unlimited).size, 1)
        // An explicit Path depth limit is still enforced and keeps the
        // Path-documented failure code.
        @Expect(@AssertThrows[JsonException](JsonPath.parse("$[?@.a == @.b]").collectValues(tree,
            limits: JsonPathLimits(maxDepth: 5))).code, "work_limit_exceeded")
    }

    @TestCase
    func pathComparisonChargesStructureAgainstFilterOperations(): Unit {
        // Structural equality inside a filter is charged from the same filter
        // operation budget, so a deep operand cannot be compared for free.
        let deep = JsonNode.parse("[[[[1]]]]")
        let path = JsonPath.parse("$[?@ == [[[1]]]]")
        @Expect(path.collectValues(deep, limits: JsonPathLimits(maxFilterOperations: 5)).size, 1)
        let error = @AssertThrows[JsonException](path.collectValues(deep,
            limits: JsonPathLimits(maxFilterOperations: 2)))
        @Expect(error.code, "work_limit_exceeded")
    }
}

// A very wide array whose child reads are counted, so a test can prove the
// descendant cursor never enumerates beyond the permitted prefix.
private class WidePathProbe <: JsonValueView {
    var childReads: Int64 = 0
    public func kind(): JsonKind { JsonKind.Array }
    public func size(): Int64 { 1000 }
    public func element(index: Int64): Option<JsonValueView> {
        childReads++
        Some<JsonValueView>(JsonNode.int64(index))
    }
    public func member(name: String): Option<JsonValueView> { None<JsonValueView> }
    public func memberName(index: Int64): String { "" }
    public func memberValue(index: Int64): JsonValueView { JsonNode.nullValue }
    public func asBool(): Bool { false }
    public func asString(): String { "" }
    public func asInt64(): Int64 { 0 }
    public func asUInt64(): UInt64 { 0 }
    public func asFloat64(): Float64 { 0.0 }
    public func asNumberText(): String { "0" }
    public func materialize(): JsonNode { JsonArray() }
    public func materialize(maxNodes: Int64): JsonNode { materialize() }
}
