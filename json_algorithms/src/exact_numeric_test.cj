package oros_json_algorithms

import oros.json.{JsonException, JsonNode}
import oros.serialization.LimitError
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ExactNumericAlgorithmsTest {
    @TestCase
    func schemaChecksMathematicalNumbers(): Unit {
        @Expect(yJsonSchemaValid("{\"enum\":[1],\"const\":1.00,\"type\":\"integer\"}", "1e0"))
        @Expect(yJsonSchemaValid("{\"type\":\"integer\"}", "1e10000000000000000000"))
        @Expect(!yJsonSchemaValid("{\"type\":\"integer\"}", "1e-10000000000000000000"))
        @Expect(!yJsonSchemaValid("{\"uniqueItems\":true}", "[0,-0.00e-12345678901234567890]"))
        @Expect(yJsonSchemaValid("{\"uniqueItems\":true}", "[9007199254740992,9007199254740993]"))
        @Expect(yJsonSchemaValid("{\"minimum\":1e99999999999999999999,\"exclusiveMaximum\":1e100000000000000000001}",
            "1e100000000000000000000"))
        @Expect(!yJsonSchemaValid("{\"exclusiveMinimum\":1e100000000000000000000}", "1e99999999999999999999"))
    }

    @TestCase
    func schemaDivisibilityBoundsExactArithmetic(): Unit {
        @Expect(yJsonSchemaValid("{\"multipleOf\":0.025}", "-0.075"))
        @Expect(!yJsonSchemaValid("{\"multipleOf\":0.025}", "0.076"))
        @Expect(yJsonSchemaValid("{\"multipleOf\":3e999999999999999999999}", "6e999999999999999999999"))
        @Expect(yJsonSchemaValid("{\"multipleOf\":0.1}", "1e999999999999999999999"))
        @Expect(@AssertThrows[LimitError](yJsonSchemaValid("{\"multipleOf\":3}", "1e4096")).limit,
            "numeric-conversion")
    }

    @TestCase
    func pathKeepsStrictOrderBeyondMachinePrecision(): Unit {
        let adjacent = JsonNode.parse("[9007199254740992,9007199254740993,1e99999999999999999999,1e100000000000000000000]")
        let large = JsonPath.parse("$[?@ > 1e99999999999999999999]").collectValues(adjacent)
        @Expect(large.size, 1)
        @Expect(large[0].asNumberText(), "1e100000000000000000000")
        let close = JsonPath.parse("$[?@ == 9007199254740993.0]").collectValues(adjacent)
        @Expect(close.size, 1)
        @Expect(close[0].asInt64(), 9007199254740993)
    }

    @TestCase
    func patchUsesExactEqualityWithoutMutatingOnFailure(): Unit {
        let target = JsonNode.parse("[1e100000000000000000000,-0.00,9007199254740993]")
        let matching = JsonPatch.parse("[{\"op\":\"test\",\"path\":\"/0\",\"value\":10e99999999999999999999}," +
            "{\"op\":\"test\",\"path\":\"/1\",\"value\":0}]")
        @Expect(matching.apply(target)[1].asNumberText(), "-0.00")
        let failing = JsonPatch.parse("[{\"op\":\"replace\",\"path\":\"/0\",\"value\":null}," +
            "{\"op\":\"test\",\"path\":\"/2\",\"value\":9007199254740992}]")
        let _ = @AssertThrows[JsonException](failing.applyInPlace(target))
        @Expect(target[0].asNumberText(), "1e100000000000000000000")
    }
}
