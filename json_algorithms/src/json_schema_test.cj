/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.*

import std.collection.*
import std.sync.*
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*

func jsonSchemaErrors(schemaText: String, instanceText: String): JsonSchemaResult {
    JsonSchema.parse(schemaText).validate(JsonNode.parse(instanceText))
}

func jsonSchemaValid(schemaText: String, instanceText: String): Bool {
    jsonSchemaErrors(schemaText, instanceText).isEmpty()
}

// A retained view after its backing document closes.
private class ClosedViewProbe <: JsonValueView {
    let failure = JsonException("backing document is closed", code: "resource_closed")
    public func kind(): JsonKind { throw failure }
    public func size(): Int64 { throw failure }
    public func element(index: Int64): Option<JsonValueView> { throw failure }
    public func member(name: String): Option<JsonValueView> { throw failure }
    public func memberName(index: Int64): String { throw failure }
    public func memberValue(index: Int64): JsonValueView { throw failure }
    public func asBool(): Bool { throw failure }
    public func asString(): String { throw failure }
    public func asInt64(): Int64 { throw failure }
    public func asUInt64(): UInt64 { throw failure }
    public func asFloat64(): Float64 { throw failure }
    public func asNumberText(): String { throw failure }
    public func materialize(): JsonNode { throw failure }
    public func materialize(maxNodes: Int64): JsonNode { throw failure }
}

private class NumberReadProbe {
    var numberTextReads: Int64 = 0
}

private class LongNumberProbeView <: JsonValueView {
    private let text: String
    private let probe: NumberReadProbe
    init(literal: String, probe!: NumberReadProbe = NumberReadProbe()) {
        this.text = literal
        this.probe = probe
    }
    public func kind(): JsonKind { JsonKind.Number }
    public func size(): Int64 { 0 }
    public func element(index: Int64): Option<JsonValueView> { None<JsonValueView> }
    public func member(name: String): Option<JsonValueView> { None<JsonValueView> }
    public func memberName(index: Int64): String { "" }
    public func memberValue(index: Int64): JsonValueView { JsonNode.nullValue }
    public func asBool(): Bool { false }
    public func asString(): String { "" }
    public func asInt64(): Int64 { throw JsonException("Expected an exact Int64 value", code: "number_out_of_range") }
    public func asUInt64(): UInt64 { throw JsonException("Expected an exact UInt64 value", code: "number_out_of_range") }
    public func asFloat64(): Float64 { throw JsonException("Expected an exact Float64 value", code: "number_out_of_range") }
    public func asNumberText(): String {
        probe.numberTextReads++
        text
    }
    prop reads: NumberReadProbe { get() { probe } }
    public func materialize(): JsonNode { JsonNode.number(text) }
    public func materialize(maxNodes: Int64): JsonNode { materialize() }
}

private class EvenLengthSchemaFormat <: JsonSchemaFormat {
    public func validate(value: String): Bool { value.toRuneArray().size % 2 == 0 }
}

private class TestSchemaFormatProvider <: JsonSchemaFormatProvider {
    public func installInto(registry: JsonSchemaFormatRegistry): Unit {
        registry.register("even-length", EvenLengthSchemaFormat())
    }
}

private class RecordingSchemaResolver <: UriResolver {
    let requests = ArrayList<String>()

    public func resolve(uri: String): Option<JsonNode> {
        requests.add(uri)
        None
    }
}

private class OneShotSchemaResolver <: UriResolver {
    var enabled: Bool = true
    var calls: Int64 = 0
    private let resource: JsonNode

    init(resource: JsonNode) { this.resource = resource }

    public func resolve(uri: String): Option<JsonNode> {
        calls++
        if (!enabled) { throw Exception("resolver called after schema compilation") }
        if (uri == "urn:test:frozen") { Some(resource.deepCopy()) }
        else { None<JsonNode> }
    }
}

@Test
class JsonSchemaTest {
    @TestCase
    func overlappingPropertiesKeepEveryAssertionAndOnlyRejectUnmatchedNames(): Unit {
        let schema = JsonSchema.parse("""
            {"properties":{"x":{"type":"integer"},"named":true},
             "patternProperties":{"^x":{"type":"boolean"},"x$":{"type":"array"}},
             "additionalProperties":false}
        """)
        let text = "{\"named\":null,\"x\":\"bad\",\"xy\":true,\"~/\":0}"
        let views: Array<JsonValueView> = [JsonNode.parse(text), Json.parseDocument(text).root()]
        for (view in views) {
            let errors = schema.validate(view)
            @Assert(errors.size, 4)
            @Expect(errors[0].schemaPath, "#/properties/x/type")
            @Expect(errors[1].schemaPath, "#/patternProperties/^x/type")
            @Expect(errors[2].schemaPath, "#/patternProperties/x$/type")
            @Expect(errors[3].schemaPath, "#/additionalProperties")
            @Expect(errors[3].instancePath, "/~0~1")
        }
    }

    @TestCase
    func namedCoverageDoesNotBypassPatternsDependenciesOrUnknownFields(): Unit {
        let schema = JsonSchema.parse("""
            {"properties":{"x":true,"optional":true},"patternProperties":{"^x$":{"type":"boolean"}},
             "dependentRequired":{"x":["optional"]},"additionalProperties":false}
        """)
        for (text in ["{\"x\":0}", "{\"x\":0,\"~/\":null}"]) {
            let views: Array<JsonValueView> = [JsonNode.parse(text), Json.parseDocument(text).root()]
            for (view in views) {
                let errors = schema.validate(view)
                @Assert(errors.size, if (view.size() == 1) { 2 } else { 3 })
                @Expect(errors[0].schemaPath, "#/patternProperties/^x$/type")
                @Expect(errors[1].schemaPath, "#/dependentRequired/x")
                if (view.size() == 2) {
                    @Expect(errors[2].schemaPath, "#/additionalProperties")
                    @Expect(errors[2].instancePath, "/~0~1")
                }
            }
        }
        @Expect(schema.isValid(JsonNode.parse("{\"optional\":null,\"x\":true}")))
    }

    @TestCase
    func keywordLookupPreservesNamesAndReferenceDiagnostics(): Unit {
        // The two assertions have equal-length names; unknown annotations must not mask either.
        @Expect(jsonSchemaValid("{\"test\":false}", "null"))
        for (extra in ["", ",\"other\":true"]) {
            let schema = JsonSchema.parse("""
                {"type":"integer","enum":[1],"abcd":true,"":0,"éé":0,"a":0,"b":0,"c":0${extra}}
            """)
            let errors = schema.validate(JsonNode.string("1"))
            @Assert(errors.size, 2)
            @Expect(errors[0].schemaPath, "#/type")
            @Expect(errors[1].schemaPath, "#/enum")
        }
        let unresolved = jsonSchemaErrors("{\"properties\":{\"~/\":{\"$ref\":\"#/missing\"}}}", "{\"~/\":1}")
        @Assert(unresolved.size, 1)
        @Expect(unresolved[0].schemaPath, "#/properties/~0~1/$ref")
        @Expect(unresolved[0].instancePath, "/~0~1")
    }

    @TestCase
    func scalarBoundsShareOneValueAndKeepViolationOrder(): Unit {
        let schema = JsonSchema.parse("""
            {"properties":{"~/":{"minLength":6,"maxLength":4,"pattern":"z"}}}
        """)
        let text = "{\"~/\":\"A中🐲e\u{301}\"}"
        let views: Array<JsonValueView> = [JsonNode.parse(text), Json.parseDocument(text).root()]
        for (view in views) {
            let errors = schema.validate(view)
            @Assert(errors.size, 3)
            @Expect(errors[0].instancePath, "/~0~1")
            @Expect(errors[0].schemaPath, "#/properties/~0~1/minLength")
            @Expect(errors[1].schemaPath, "#/properties/~0~1/maxLength")
            @Expect(errors[2].schemaPath, "#/properties/~0~1/pattern")
        }
        let exact = JsonSchema.parse("{\"minLength\":3,\"maxLength\":3}")
        @Expect(exact.isValid(JsonNode.string("🐲e\u{301}")))
        @Expect(!exact.isValid(JsonNode.string("🐲é")))
    }

    @TestCase
    func repeatedReferencesChargeEvenOnHitsAndResetAfterFailure(): Unit {
        let text = """
            {"$defs":{"x":{"type":"string"}},"items":{"$ref":"#/$defs/x"}}
        """
        let validator = JsonSchema.parse(text,
            config: JsonSchemaConfig(limits: JsonSchemaLimits(maxRefResolutions: 2))).validator()
        let bad = validator.validate(JsonNode.parse("[\"a\",1]"))
        @Assert(bad.size, 1)
        @Expect(bad[0].instancePath, "/1")
        @Expect(bad[0].schemaPath, "#/$defs/x/type")
        let over = @AssertThrows[JsonException](validator.validate(JsonNode.parse("[\"a\",\"b\",\"c\"]")))
        @Expect(over.code, "work_limit_exceeded")
        @Expect(validator.validate(JsonNode.parse("[\"a\",\"b\"]")).valid)
    }

    @TestCase
    func regexBudgetSpansItemsButNotConcurrentCalls(): Unit {
        let validator = JsonSchema.parse("{\"items\":{\"pattern\":\"a\"}}",
            config: JsonSchemaConfig(limits: JsonSchemaLimits(maxRegexSteps: 8))).validator()
        let pair = JsonNode.parse("[\"a\",\"a\"]")
        let triple = JsonNode.parse("[\"a\",\"a\",\"a\"]")
        let barrier = Barrier(2)
        let other = spawn {
            barrier.wait(timeout: Duration.second * 5)
            validator.validate(pair)
        }
        barrier.wait(timeout: Duration.second * 5)
        @Expect(@AssertThrows[JsonException](validator.validate(triple)).code, "work_limit_exceeded")
        @Expect(other.get().valid)
        @Expect(validator.validate(pair).valid)
    }

    @TestCase
    func tableBudgetSpansPatternsAndResetsAcrossConcurrentValidations(): Unit {
        let schema = JsonSchema.parse("""
            {"allOf":[{"pattern":"^[a-z]+$"},{"pattern":"^(?:a|b)*$"}]}
        """, config: JsonSchemaConfig(limits: JsonSchemaLimits(maxRegexSteps: 16384)))
        let builder = StringBuilder()
        for (_ in 0..8191) { builder.append("a") }
        let exact = JsonNode.string(builder.toString())
        builder.append("b")
        let over = JsonNode.string(builder.toString())
        let validator = schema.validator()
        let barrier = Barrier(2)
        let other = spawn {
            barrier.wait(timeout: Duration.second * 5)
            validator.validate(exact)
        }
        barrier.wait(timeout: Duration.second * 5)
        let error = @AssertThrows[JsonException](validator.validate(over))
        @Expect(error.code, "work_limit_exceeded")
        @Expect(other.get().valid)
        @Expect(validator.validate(exact).valid)
        let mismatch = validator.validate(JsonNode.string("abc"))
        @Assert(mismatch.size, 1)
        @Expect(mismatch[0].schemaPath, "#/allOf/1/pattern")
    }

    @TestCase
    func schemaSnapshotsDocumentAndDefaultFormats(): Unit {
        let source = JsonNode.parse("{\"type\":\"string\"}")
        let schema = JsonSchema.fromValue(source)
        source.asObject().put("type", JsonNode.string("integer"))
        @Expect(schema.validate(JsonNode.parse("\"ok\"")).isEmpty())
        let exposed = schema.document
        exposed.asObject().put("type", JsonNode.string("integer"))
        @Expect(schema.validate(JsonNode.parse("\"still a string\"")).isEmpty())
        @Expect(!schema.validate(JsonNode.parse("42")).isEmpty())
        let _ = @AssertThrows[IllegalStateException](
            JsonSchemaConfig.defaults.formats.register("mutable-default", EvenLengthSchemaFormat()))
    }
    @TestCase
    func booleanSchemasAcceptAndReject(): Unit {
        @Expect(jsonSchemaValid("true", "{\"anything\":1}"))
        let errors = jsonSchemaErrors("false", "null")
        @Expect(errors.size, 1)
        @Expect(errors[0].instancePath, "")
        @Expect(errors[0].schemaPath, "#")
    }

    @TestCase
    func typeKeywordSupportsSingleAndUnionTypes(): Unit {
        @Expect(jsonSchemaValid("{\"type\":\"object\"}", "{\"id\":1}"))
        @Expect(jsonSchemaValid("{\"type\":[\"string\",\"integer\"]}", "42"))

        let errors = jsonSchemaErrors("{\"type\":\"array\"}", "{\"id\":1}")
        @Expect(errors.size, 1)
        @Expect(errors[0].schemaPath, "#/type")
        @Expect(errors[0].message.contains("expected type array"))
    }

    @TestCase
    func objectRequiredAndPropertiesReportNestedPaths(): Unit {
        let schema = "{\"type\":\"object\",\"required\":[\"id\",\"name\"],\"properties\":{\"id\":{\"type\":\"integer\"},\"name\":{\"minLength\":2}}}"
        @Expect(jsonSchemaValid(schema, "{\"id\":7,\"name\":\"Li\"}"))

        let errors = jsonSchemaErrors(schema, "{\"id\":\"7\",\"name\":\"L\"}")
        @Expect(errors.size, 2)
        @Expect(errors[0].instancePath, "/id")
        @Expect(errors[0].schemaPath, "#/properties/id/type")
        @Expect(errors[1].instancePath, "/name")
        @Expect(errors[1].schemaPath, "#/properties/name/minLength")

        let missing = jsonSchemaErrors(schema, "{\"id\":1}")
        @Expect(missing.size, 1)
        @Expect(missing[0].schemaPath, "#/required/1")
        @Expect(missing[0].message.contains("missing required property name"))
    }

    @TestCase
    func itemsValidatesEveryArrayElement(): Unit {
        let schema = "{\"type\":\"array\",\"items\":{\"type\":\"integer\",\"minimum\":0}}"
        @Expect(jsonSchemaValid(schema, "[0,1,2]"))

        let errors = jsonSchemaErrors(schema, "[0,-1,\"x\"]")
        @Expect(errors.size, 2)
        @Expect(errors[0].instancePath, "/1")
        @Expect(errors[0].schemaPath, "#/items/minimum")
        @Expect(errors[1].instancePath, "/2")
        @Expect(errors[1].schemaPath, "#/items/type")
    }

    @TestCase
    func enumAndConstUseJsonValueSemantics(): Unit {
        @Expect(jsonSchemaValid("{\"enum\":[1,\"two\",{\"ok\":true}]}", "{\"ok\":true}"))
        @Expect(jsonSchemaValid("{\"const\":{\"id\":1,\"tags\":[\"a\"]}}", "{\"tags\":[\"a\"],\"id\":1}"))

        let enumErrors = jsonSchemaErrors("{\"enum\":[1,2,3]}", "4")
        @Expect(enumErrors.size, 1)
        @Expect(enumErrors[0].schemaPath, "#/enum")

        let constErrors = jsonSchemaErrors("{\"const\":\"fixed\"}", "\"other\"")
        @Expect(constErrors.size, 1)
        @Expect(constErrors[0].schemaPath, "#/const")
    }

    @TestCase
    func numericAndStringBoundsAreAppliedByInstanceType(): Unit {
        @Expect(jsonSchemaValid("{\"minimum\":1,\"maximum\":3}", "2"))
        @Expect(jsonSchemaValid("{\"minLength\":2,\"maxLength\":3}", "\"仓颉\""))

        let numberErrors = jsonSchemaErrors("{\"minimum\":1,\"maximum\":3}", "4")
        @Expect(numberErrors.size, 1)
        @Expect(numberErrors[0].schemaPath, "#/maximum")

        let stringErrors = jsonSchemaErrors("{\"minLength\":2,\"maxLength\":3}", "\"a\"")
        @Expect(stringErrors.size, 1)
        @Expect(stringErrors[0].schemaPath, "#/minLength")
    }

    @TestCase
    func combinatorsAllOfAnyOfOneOfAndNot(): Unit {
        @Expect(jsonSchemaValid("{\"allOf\":[{\"type\":\"integer\"},{\"minimum\":1}]}", "3"))
        @Expect(jsonSchemaValid("{\"anyOf\":[{\"type\":\"string\"},{\"type\":\"integer\"}]}", "3"))
        @Expect(jsonSchemaValid("{\"oneOf\":[{\"type\":\"string\"},{\"type\":\"integer\"}]}", "\"x\""))
        @Expect(jsonSchemaValid("{\"not\":{\"type\":\"null\"}}", "true"))

        let allOfErrors = jsonSchemaErrors("{\"allOf\":[{\"type\":\"integer\"},{\"minimum\":1}]}", "0")
        @Expect(allOfErrors.size, 1)
        @Expect(allOfErrors[0].schemaPath, "#/allOf/1/minimum")

        let anyOfErrors = jsonSchemaErrors("{\"anyOf\":[{\"type\":\"string\"},{\"type\":\"array\"}]}", "false")
        @Expect(anyOfErrors.size, 1)
        @Expect(anyOfErrors[0].schemaPath, "#/anyOf")

        let oneOfErrors = jsonSchemaErrors("{\"oneOf\":[{\"type\":\"number\"},{\"type\":\"integer\"}]}", "1")
        @Expect(oneOfErrors.size, 1)
        @Expect(oneOfErrors[0].message.contains("matched 2"))

        let notErrors = jsonSchemaErrors("{\"not\":{\"type\":\"null\"}}", "null")
        @Expect(notErrors.size, 1)
        @Expect(notErrors[0].schemaPath, "#/not")
    }

    @TestCase
    func localRefResolvesDefinitionsAndReportsTargetSchemaPath(): Unit {
        let schema = "{\"$defs\":{\"positiveId\":{\"type\":\"integer\",\"minimum\":1}},\"type\":\"object\",\"properties\":{\"id\":{\"$ref\":\"#/$defs/positiveId\"}}}"
        @Expect(jsonSchemaValid(schema, "{\"id\":7}"))

        let errors = jsonSchemaErrors(schema, "{\"id\":0}")
        @Expect(errors.size, 1)
        @Expect(errors[0].instancePath, "/id")
        @Expect(errors[0].schemaPath, "#/$defs/positiveId/minimum")
    }

    @TestCase
    func invalidLocalRefReturnsValidationError(): Unit {
        let errors = jsonSchemaErrors("{\"$ref\":\"#/$defs/missing\"}", "1")
        @Expect(errors.size, 1)
        @Expect(errors[0].schemaPath, "#/$ref")
        @Expect(errors[0].message.contains("unresolved local $ref"))
    }

    @TestCase
    func draft202012NumericStringArrayAndObjectKeywords(): Unit {
        @Expect(jsonSchemaValid("{\"multipleOf\":0.01,\"exclusiveMinimum\":1}", "1.25"))
        @Expect(!jsonSchemaValid("{\"multipleOf\":0.01}", "1.001"))
        @Expect(jsonSchemaValid("{\"type\":\"integer\"}", "1.0"))
        @Expect(!jsonSchemaValid("{\"pattern\":\"^[A-Z]+$\"}", "\"Ab\""))
        let arraySchema = "{\"prefixItems\":[{\"type\":\"string\"}],\"items\":{\"type\":\"integer\"}," +
            "\"contains\":{\"minimum\":10},\"minContains\":1,\"uniqueItems\":true}"
        @Expect(jsonSchemaValid(arraySchema, "[\"id\",10,11]"))
        @Expect(!jsonSchemaValid(arraySchema, "[\"id\",2,2]"))
        let objectSchema = "{\"properties\":{\"id\":true,\"name\":true},\"patternProperties\":{\"^x-\":{\"type\":\"string\"}}," +
            "\"additionalProperties\":false,\"dependentRequired\":{\"id\":[\"name\"]}}"
        @Expect(jsonSchemaValid(objectSchema, "{\"id\":1,\"name\":\"n\",\"x-a\":\"v\"}"))
        @Expect(!jsonSchemaValid(objectSchema, "{\"id\":1,\"other\":true}"))
    }

    @TestCase
    func schemaRegexesCompileOnceWhileRegexFormatValidatesEcmaSyntax(): Unit {
        @Expect(@AssertThrows[JsonException](JsonSchema.parse("{\"pattern\":\"(a)\\\\1\"}")).code,
            "invalid_regex")

        let assertion = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion)
        @Expect(JsonSchema.parse("{\"format\":\"regex\"}", config: assertion)
            .isValid(JsonNode.string("^[A-Z]+$")))
        let regexFormat = JsonSchema.parse("{\"format\":\"regex\"}", config: assertion)
        @Expect(regexFormat.isValid(JsonNode.string("(?<name>x)")))
        @Expect(regexFormat.isValid(JsonNode.string("(?<n>a)\\k<n>")))
        @Expect(regexFormat.isValid(JsonNode.string("(?<=a+)b")))
        @Expect(regexFormat.isValid(JsonNode.string("(a)\\1")))
        @Expect(!regexFormat.isValid(JsonNode.string("\\a")))
        @Expect(!regexFormat.isValid(JsonNode.string("(?P<name>x)")))
        @Expect(!regexFormat.isValid(JsonNode.string("(?i)abc")))

        let configured = JsonSchemaConfig(limits: JsonSchemaLimits(maxRegexSteps: 200))
        let schema = JsonSchema.parse("{\"pattern\":\"^(a+)+$\"}", config: configured)
        let value = StringBuilder()
        for (_ in 0..1000) { value.append("a") }
        value.append("X")
        @Expect(@AssertThrows[JsonException](schema.isValid(JsonNode.string(value.toString()))).code,
            "work_limit_exceeded")
    }

    @TestCase
    func registryResolvesExternalPointersAndAnchors(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("urn:test:defs", "{\"$defs\":{\"positive\":{\"$anchor\":\"positive\",\"type\":\"integer\",\"minimum\":1}}}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
        @Expect(JsonSchema.parse("{\"$ref\":\"urn:test:defs#positive\"}", config: config).validator().isValid(JsonNode.int64(2)))
        @Expect(!JsonSchema.parse("{\"$ref\":\"urn:test:defs#/$defs/positive\"}", config: config).validator().isValid(JsonNode.int64(0)))
    }

    @TestCase
    func resolverVisitsNestedChildrenInKeywordAndMemberOrder(): Unit {
        let resolver = RecordingSchemaResolver()
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(resolver))
        let _ = JsonSchema.parse("""
            {"properties":{"z":{"$ref":"urn:test:z"},"a":{"$ref":"urn:test:a"}},
             "definitions":{},"$defs":{"last":{"$ref":"urn:test:last"}},
             "anyOf":[{"$ref":"urn:test:other"}],
             "allOf":[true,{"items":{"$ref":"urn:test:inner"}},{"$ref":"urn:test:next"}],
             "not":{"$ref":"urn:test:not"},"items":{"$ref":"urn:test:first"},
             "default":{"$ref":"urn:test:ignored"}}
        """, config: config)
        let expected = ["first", "not", "inner", "next", "other", "last", "z", "a"]
        @Assert(resolver.requests.size, expected.size)
        for (i in 0..expected.size) {
            @Expect(resolver.requests[i], "urn:test:${expected[i]}")
        }
    }

    @TestCase
    func anchorSearchResumesAfterNestedResourceAndEmptyMap(): Unit {
        for (keyword in ["$ref", "$dynamicRef"]) {
            let schema = JsonSchema.parse("""
                {"$id":"https://example.test/root","${keyword}":"#target",
                 "items":{"$id":"nested","$dynamicAnchor":"target","type":"boolean"},
                 "allOf":[true,{"properties":{}}],"$defs":{},
                 "definitions":{"entry":{"$dynamicAnchor":"target","type":"integer"}}}
            """)
            @Expect(schema.isValid(JsonNode.int64(1)))
            @Expect(!schema.isValid(JsonNode.boolean(true)))
        }
    }

    @TestCase
    func bundledResourcesAndNestedPatternsCompileWithoutResolver(): Unit {
        let schema = JsonSchema.parse("""
            {"$id":"https://example.test/root","$ref":"child",
             "$defs":{"inner":{"$id":"child","allOf":[{"items":{"pattern":"^ok$"}}]}}}
        """)
        @Expect(schema.isValid(JsonNode.parse("[\"ok\"]")))
        @Expect(!schema.isValid(JsonNode.parse("[\"no\"]")))
        let missing = jsonSchemaErrors("{\"$ref\":\"https://example.test/missing\"}", "null")
        @Assert(missing.size, 1)
        @Expect(missing[0].schemaPath, "#/$ref")
    }

    @TestCase
    func invalidChildShapePrecedesExternalResolutionAndRegexCompilation(): Unit {
        let resolver = OneShotSchemaResolver(JsonNode.boolean(true))
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(resolver))
        let error = @AssertThrows[JsonException](JsonSchema.parse("""
            {"$ref":"urn:test:frozen","pattern":"[","properties":{"~/":{"allOf":[{"items":{"type":0}}]}}}
        """, config: config))
        @Expect(error.message.contains("#/properties/~0~1/allOf/0/items/type"))
        @Expect(resolver.calls, 0)
    }

    @TestCase
    func resolverGraphIsDetachedDuringCompilation(): Unit {
        let resolver = OneShotSchemaResolver(JsonNode.parse("{\"type\":\"integer\"}"))
        let schema = JsonSchema.parse("{\"$ref\":\"urn:test:frozen\"}",
            config: JsonSchemaConfig(resolver: Some<UriResolver>(resolver)))
        @Expect(resolver.calls, 1)
        @Expect(schema.config.resolver.isNone())
        resolver.enabled = false
        @Expect(schema.isValid(JsonNode.int64(7)))
        @Expect(!schema.isValid(JsonNode.string("7")))
        @Expect(resolver.calls, 1)
    }

    @TestCase
    func unsupportedDialectAndOptInFormatAssertion(): Unit {
        @AssertThrows[JsonException](JsonSchema.parse("{\"$schema\":\"http://json-schema.org/draft-07/schema#\"}"))
        @Expect(JsonSchema.parse("{\"format\":\"ipv4\"}").validator().isValid(JsonNode.string("999.1.1.1")))
        let strict = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion)
        @Expect(!JsonSchema.parse("{\"format\":\"ipv4\"}", config: strict).validator().isValid(JsonNode.string("999.1.1.1")))
    }

    @TestCase
    func formatModesTreatUnknownFormatsAsAnnotations(): Unit {
        let unknownSchema = "{\"format\":\"application-specific\"}"
        @Expect(JsonSchema.parse(unknownSchema).validator().isValid(JsonNode.string("value")))
        let assertion = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion)
        @Expect(JsonSchema.parse(unknownSchema, config: assertion).validator().isValid(JsonNode.string("value")))

        let formats = JsonSchemaFormatRegistry.withCoreFormats()
        formats.install(TestSchemaFormatProvider())
        let configured = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion, formats: formats)
        @Expect(JsonSchema.parse("{\"format\":\"even-length\"}", config: configured)
            .validator().isValid(JsonNode.string("仓颉")))
        @Expect(!JsonSchema.parse("{\"format\":\"even-length\"}", config: configured)
            .validator().isValid(JsonNode.string("json!")))
        @AssertThrows[IllegalArgumentException](formats.register("even-length", EvenLengthSchemaFormat()))
    }

    @TestCase
    func concurrentValidateCallsAreIndependent(): Unit {
        let schema = JsonSchema.parse("""
            {"type":"object","required":["id"],"properties":{"id":{"type":"integer","minimum":1}},
             "anyOf":[{"required":["a"]},{"required":["b"]}],
             "patternProperties":{"^x-":{"type":"string"}}}
        """)
        let validator = schema.validator()
        let valid = JsonNode.parse("{\"id\":7,\"a\":1,\"x-note\":\"n\"}")
        let invalid = JsonNode.parse("{\"id\":0,\"b\":true}")
        let barrier = Barrier(3)
        let ready = SyncCounter(3)
        let start = SyncCounter(1)
        let futures = ArrayList<Future<JsonSchemaResult>>()
        for (_ in 0..3) {
            futures.add(spawn {
                ready.dec()
                start.waitUntilZero(timeout: Duration.second * 5)
                barrier.wait(timeout: Duration.second * 5)
                schema.validate(valid)
            })
        }
        ready.waitUntilZero(timeout: Duration.second * 5)
        start.dec()
        for (future in futures) {
            let result = future.get()
            @Expect(result.valid)
            @Expect(result.size, 0)
        }
        // 同一 validator 继续给出独立、正确的结果
        @Expect(validator.validate(invalid).size, 1)
        @Expect(validator.validate(valid).isEmpty())
    }

    @TestCase
    func concurrentValidateAndIsValidAreIndependent(): Unit {
        let schema = JsonSchema.parse(
            "{\"type\":\"object\",\"required\":[\"id\"],\"properties\":{\"id\":{\"type\":\"integer\",\"minimum\":1}}}")
        let validator = schema.validator()
        let valid = JsonNode.parse("{\"id\":7}")
        let invalid = JsonNode.parse("{\"id\":0}")
        let barrier = Barrier(4)
        let ready = SyncCounter(4)
        let start = SyncCounter(1)
        let futures = ArrayList<Future<Bool>>()
        for (_ in 0..3) {
            futures.add(spawn {
                ready.dec()
                start.waitUntilZero(timeout: Duration.second * 5)
                barrier.wait(timeout: Duration.second * 5)
                validator.isValid(invalid)
            })
        }
        ready.waitUntilZero(timeout: Duration.second * 5)
        start.dec()
        barrier.wait(timeout: Duration.second * 5)
        let mainResult = validator.validate(valid)
        @Expect(mainResult.valid)
        for (future in futures) { @Expect(!future.get()) }
        // 同一 validator 继续给出独立、正确的结果
        @Expect(validator.isValid(valid))
        @Expect(!validator.validate(invalid).isEmpty())
    }

    @TestCase
    func pureRefusesRequiredFormatVocabularyWithoutTheFullInventory(): Unit {
        let registry = JsonSchemaRegistry()
        let meta = "https://example.test/required-formats"
        registry.register(meta, """
            {"$vocabulary":{"https://json-schema.org/draft/2020-12/vocab/format-assertion":true}}
        """)
        registry.register("https://example.test/asserting-ipv4",
            "{\"$schema\":\"${meta}\",\"format\":\"ipv4\"}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
        // Having the only format named by the schema is insufficient. Even
        // a schema naming no formats still requires the entire vocabulary.
        for (text in [
            "{\"$schema\":\"${meta}\",\"format\":\"ipv4\"}",
            "{\"$schema\":\"${meta}\"}",
            "{\"$ref\":\"https://example.test/asserting-ipv4\"}"
        ]) {
            let refused = @AssertThrows[JsonException](JsonSchema.parse(text, config: config))
            @Expect(refused.code, "unsupported_schema_vocabulary")
            @Expect(refused.message.contains("idn-email"))
        }
    }

    @TestCase
    func pureRefusesRequiredFormatVocabularyFromBundledMetaschema(): Unit {
        for (suffix in ["", "#"]) {
            let refused = @AssertThrows[JsonException](JsonSchema.parse("""
                {"$id":"https://example.test/bundle/root","$ref":"https://example.test/bundle/strict",
                 "$defs":{
                   "strict":{"$id":"strict${suffix}","$schema":"https://example.test/bundle/meta","format":"ipv4"},
                   "meta":{"$id":"meta${suffix}","$vocabulary":{
                     "https://json-schema.org/draft/2020-12/vocab/format-assertion":true}}
                 }}
                """))
            @Expect(refused.code, "unsupported_schema_vocabulary")
        }
    }

    @TestCase
    func ipv6DottedQuadOccupiesTheLowOrder32Bits(): Unit {
        let schema = JsonSchema.parse("{\"format\":\"ipv6\"}",
            config: JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion))
        for (value in ["::192.0.2.1", "2001:db8::192.0.2.1", "1:2:3:4:5:6:192.0.2.1"]) {
            @Expect(schema.isValid(JsonNode.string(value)))
        }
        for (value in ["192.0.2.1::", "2001:db8:192.0.2.1::", "::192.0.2.1:1", "::+192.0.2.1"]) {
            @Expect(!schema.isValid(JsonNode.string(value)))
        }
    }

    @TestCase
    func pureProcessesAnOptionalUnsupportedVocabularyWithoutAsserting(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("https://example.test/optional-formats", """
            {"$vocabulary":{"https://json-schema.org/draft/2020-12/vocab/format-assertion":false}}
        """)
        let schema = JsonSchema.parse("""
            {"$schema":"https://example.test/optional-formats","format":"ipv4"}
        """, config: JsonSchemaConfig(resolver: Some<UriResolver>(registry)))
        @Expect(schema.isValid(JsonNode.string("127.0.0.1")))
        @Expect(schema.isValid(JsonNode.string("not-an-ipv4")))
    }

    @TestCase
    func schemaComparisonSharesPathDepthAndChargesKeyLookups(): Unit {
        // Comparison depth continues from the validation path already walked.
        let nested = JsonSchema.parse("{\"properties\":{\"x\":{\"const\":{\"y\":0}}}}",
            config: JsonSchemaConfig(limits: JsonSchemaLimits(maxDepth: 1)))
        @Expect(@AssertThrows[JsonException](nested.validate(
            JsonNode.parse("{\"x\":{\"y\":0}}"))).code, "max_depth")

        // An N-member object comparison charges per key lookup, not once.
        let wide = StringBuilder()
        for (index in 0..60) {
            if (index > 0) { wide.append(",") }
            wide.append("\"k${index}\":${index}")
        }
        let objectText = "{" + wide.toString() + "}"
        let schema = JsonSchema.parse("{\"const\":" + objectText + "}",
            config: JsonSchemaConfig(limits: JsonSchemaLimits(maxEvaluations: 70)))
        @Expect(@AssertThrows[JsonException](schema.validate(
            JsonNode.parse(objectText))).code, "work_limit_exceeded")
    }

    @TestCase
    func builtinMetaschemaRefPropagatesReadFailureAndKeepsShapeMismatch(): Unit {
        // A closed backend fails while materializing the instance. That is an
        // I/O failure, not a schema mismatch, so it must propagate through both
        // validation entry points instead of becoming a violation.
        let closed = ClosedViewProbe()
        let schema = JsonSchema.parse(
            "{\"$ref\":\"https://json-schema.org/draft/2020-12/schema\"}")
        let validateError = @AssertThrows[JsonException](schema.validate(closed))
        let isValidError = @AssertThrows[JsonException](schema.validator().isValid(closed))
        @Expect(refEq(validateError, closed.failure))
        @Expect(refEq(isValidError, closed.failure))
        // A readable non-schema value still reports a normal shape violation at
        // the reference keyword.
        let violations = schema.validate(JsonNode.int64(7))
        @Expect(violations.size, 1)
        @Expect(violations[0].code, "schema_validation")
        @Expect(violations[0].schemaPath, "#/$ref")
        @Expect(!schema.isValid(JsonNode.int64(7)))
    }

    @TestCase
    func admittedLongNumbersStayValidWithoutUnrelatedValueLimits(): Unit {
        // A view the parser admitted keeps working for a schema without numeric
        // keywords, and for exact number handling, even when its token is
        // longer than a fresh decoder `Limits()` would accept.
        let digits = StringBuilder()
        for (_ in 0..(1 << 20)) { digits.append("7") }
        let integerText = digits.toString()
        // A schema without numeric keywords must not read the number text at
        // all; a raised cap alone would not prove conversion is deferred.
        let unconstrainedProbe = LongNumberProbeView(integerText)
        @Expect(JsonSchema.parse("{}").isValid(unconstrainedProbe))
        @Expect(unconstrainedProbe.reads.numberTextReads, 0)
        @Expect(JsonSchema.fromValue(JsonNode.boolean(true)).isValid(unconstrainedProbe))
        @Expect(unconstrainedProbe.reads.numberTextReads, 0)
        let kindProbe = LongNumberProbeView(integerText)
        @Expect(JsonSchema.parse("{\"type\":\"number\"}").isValid(kindProbe))
        @Expect(kindProbe.reads.numberTextReads, 0)
        // Exact checks do read the admitted literal and still succeed.
        let exactProbe = LongNumberProbeView(integerText)
        @Expect(JsonSchema.parse("{\"type\":\"integer\"}").isValid(exactProbe))
        @Expect(JsonSchema.parse("{\"minimum\":1}").isValid(exactProbe))
        @Expect(exactProbe.reads.numberTextReads > 0)
        // A decimal of the same admitted length must still compare and fail
        // integer, proving the exact path is used rather than a host float.
        let fractional: JsonValueView = LongNumberProbeView(integerText + ".5")
        @Expect(!JsonSchema.parse("{\"type\":\"integer\"}").isValid(fractional))
        @Expect(JsonSchema.parse("{\"minimum\":1}").isValid(fractional))
    }

    @TestCase
    func schemaComparisonChargesNestedStructureAndDepth(): Unit {
        // One charged enum/const/uniqueItems comparison must not walk an
        // unbounded subtree without spending the shared evaluation budget.
        let nested = JsonNode.parse("{\"a\":{\"b\":{\"c\":1}}}")
        let schema = JsonSchema.parse("{\"const\":{\"a\":{\"b\":{\"c\":1}}}}",
            config: JsonSchemaConfig(limits: JsonSchemaLimits(maxEvaluations: 3)))
        @Expect(@AssertThrows[JsonException](schema.validate(nested)).code, "work_limit_exceeded")

        let unique = JsonSchema.parse("{\"uniqueItems\":true}",
            config: JsonSchemaConfig(limits: JsonSchemaLimits(maxEvaluations: 2)))
        let wide = JsonNode.parse("[{\"k\":1},{\"k\":2}]")
        @Expect(@AssertThrows[JsonException](unique.validate(wide)).code, "work_limit_exceeded")

        let deep = JsonNode.parse("[[[[1]]]]")
        let deepSchema = JsonSchema.parse("{\"const\":[[[[1]]]]}",
            config: JsonSchemaConfig(limits: JsonSchemaLimits(maxDepth: 1)))
        @Expect(@AssertThrows[JsonException](deepSchema.validate(deep)).code, "max_depth")
    }
}
