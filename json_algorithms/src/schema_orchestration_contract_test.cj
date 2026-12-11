/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.*

import std.unittest.*
import std.unittest.testmacro.*

func yJsonSchemaConstructionRejects(schemaText: String): Unit {
    let error = @AssertThrows[JsonException](JsonSchema.parse(schemaText))
    @Expect(error.code, "json_error")
}

@Test
class SchemaOrchestrationContractTest {
    @TestCase
    func refAndSiblingKeywordsPreserveOrderAndTargetPaths(): Unit {
        let schema = JsonSchema.parse(
            "{\"$defs\":{\"positive\":{\"minimum\":1}}," +
            "\"$ref\":\"#/$defs/positive\",\"maximum\":-1}")
        let instance = JsonNode.parse("0")
        let result = schema.validate(instance)

        @Expect(result.valid, false)
        @Expect(schema.isValid(instance), false)
        @Assert(result.size, 2)
        @Expect(result[0].instancePath, "")
        @Expect(result[0].schemaPath, "#/$defs/positive/minimum")
        @Expect(result[0].code, "schema_validation")
        @Expect(result[1].instancePath, "")
        @Expect(result[1].schemaPath, "#/maximum")
        @Expect(result[1].code, "schema_validation")
    }

    @TestCase
    func nestedResourceScopeResolvesRelativeRefAndReportsAbsoluteTarget(): Unit {
        let schema = JsonSchema.parse(
            "{\"$id\":\"https://example.com/root.json\",\"$defs\":{\"inner\":{" +
            "\"$id\":\"inner.json\",\"$defs\":{\"positive\":{\"type\":\"integer\"," +
            "\"minimum\":1}},\"$ref\":\"#/$defs/positive\"}}," +
            "\"properties\":{\"id\":{\"$ref\":\"inner.json\"}}}")
        let invalid = schema.validate(JsonNode.parse("{\"id\":0}"))

        @Expect(invalid.valid, false)
        @Assert(invalid.size, 1)
        @Expect(invalid[0].instancePath, "/id")
        @Expect(invalid[0].schemaPath,
            "https://example.com/inner.json#/$defs/positive/minimum")
        @Expect(invalid[0].code, "schema_validation")
        @Expect(schema.validate(JsonNode.parse("{\"id\":1}")).valid, true)
    }

    @TestCase
    func malformedUnusedChildSchemasAreRejectedDuringConstruction(): Unit {
        @AssertThrows[JsonException](JsonSchema.parse(
            "{\"properties\":{\"unused\":{\"required\":[1]}}}"))
        @AssertThrows[JsonException](JsonSchema.parse(
            "{\"$defs\":{\"unused\":{\"type\":17}}}"))
        @AssertThrows[JsonException](JsonSchema.parse(
            "{\"definitions\":{\"unused\":{\"allOf\":[17]}}}"))
    }

    @TestCase
    func booleanChildSchemasRemainValidSchemas(): Unit {
        let schema = JsonSchema.parse(
            "{\"properties\":{\"items/~\":false}," +
            "\"$defs\":{\"unused\":false},\"definitions\":{\"unused\":true}}")
        @Expect(schema.isValid(JsonNode.parse("{}")), true)
        @Expect(schema.isValid(JsonNode.parse("{\"items/~\":1}")), false)
    }

    @TestCase
    func objectKeywordFamiliesPreserveViolationOrderAndEscapedPaths(): Unit {
        let schema = JsonSchema.parse(
            "{\"required\":[\"missing\"],\"properties\":{\"a/~\":{\"type\":\"integer\"}}," +
            "\"minProperties\":3,\"patternProperties\":{\"^a\":{\"minimum\":2}}," +
            "\"propertyNames\":{\"minLength\":4},\"dependentRequired\":{\"a/~\":[\"other\"]}," +
            "\"dependentSchemas\":{\"a/~\":{\"required\":[\"dep\"]}},\"additionalProperties\":false}")
        let instance = JsonNode.parse("{\"a/~\":0,\"extra\":true}")
        let result = schema.validate(instance)
        @Expect(schema.isValid(instance), false)
        @Assert(result.size, 7)
        let schemaPaths = ["#/required/0", "#/minProperties", "#/patternProperties/^a/minimum",
            "#/propertyNames/minLength", "#/dependentRequired/a~1~0",
            "#/dependentSchemas/a~1~0/required/0", "#/additionalProperties"]
        let instancePaths = ["", "", "/a~1~0", "/a~1~0", "", "", "/extra"]
        for (index in 0..result.size) {
            @Expect(result[index].schemaPath, schemaPaths[index])
            @Expect(result[index].instancePath, instancePaths[index])
            @Expect(result[index].code, "schema_validation")
        }
    }

    @TestCase
    func explicitAndPatternPropertiesAreNotAdditionalProperties(): Unit {
        let schema = JsonSchema.parse(
            "{\"properties\":{\"fixed\":true},\"patternProperties\":{\"^x\":true}," +
            "\"additionalProperties\":false}")
        @Expect(schema.isValid(JsonNode.parse("{\"fixed\":1,\"x-one\":2}")), true)
        let result = schema.validate(JsonNode.parse("{\"fixed\":1,\"x-one\":2,\"other/~\":3}"))
        @Assert(result.size, 1)
        @Expect(result[0].schemaPath, "#/additionalProperties")
        @Expect(result[0].instancePath, "/other~1~0")
    }

    @TestCase
    func malformedSupportedKeywordsAreRejectedDuringConstruction(): Unit {
        for (schemaText in [
            "{\"minItems\":\"two\"}", "{\"maxItems\":-1}", "{\"minItems\":1.5}",
            "{\"maxItems\":9223372036854775808}",
            "{\"minProperties\":\"one\"}", "{\"maxProperties\":-2}",
            "{\"minContains\":\"one\"}", "{\"maxContains\":-1}",
            "{\"minLength\":\"two\"}", "{\"maxLength\":-1}",
            "{\"multipleOf\":0}", "{\"multipleOf\":-2}", "{\"multipleOf\":\"two\"}",
            "{\"exclusiveMinimum\":\"1\"}", "{\"exclusiveMaximum\":null}",
            "{\"minimum\":\"1\"}", "{\"maximum\":[]}", "{\"uniqueItems\":\"true\"}",
            "{\"required\":[\"a\",1]}", "{\"required\":\"a\"}", "{\"required\":[\"a\",\"a\"]}",
            "{\"dependentRequired\":{\"a\":[1]}}", "{\"dependentRequired\":[1]}",
            "{\"dependentRequired\":{\"a\":[\"b\",\"b\"]}}",
            "{\"enum\":{}}", "{\"format\":7}", "{\"pattern\":true}",
            "{\"type\":17}", "{\"type\":[]}", "{\"type\":[\"string\",\"string\"]}",
            "{\"type\":[\"string\",\"money\"]}", "{\"type\":[\"string\",17]}"
        ]) {
            yJsonSchemaConstructionRejects(schemaText)
        }
        for (keyword in ["$schema", "$id", "$anchor", "$dynamicAnchor", "$ref", "$dynamicRef"]) {
            yJsonSchemaConstructionRejects("{\"${keyword}\":17}")
        }
    }

    @TestCase
    func malformedUnusedSchemasAreRejectedThroughEveryChildLocation(): Unit {
        for (keyword in ["additionalProperties", "unevaluatedProperties", "unevaluatedItems",
            "propertyNames", "contains", "contentSchema", "items", "then", "else", "if", "not"]) {
            yJsonSchemaConstructionRejects("{\"${keyword}\":5}")
            yJsonSchemaConstructionRejects("{\"${keyword}\":{\"minItems\":\"two\"}}")
        }
        for (keyword in ["allOf", "anyOf", "oneOf", "prefixItems"]) {
            yJsonSchemaConstructionRejects("{\"${keyword}\":5}")
            yJsonSchemaConstructionRejects("{\"${keyword}\":[]}")
            yJsonSchemaConstructionRejects("{\"${keyword}\":[true,5]}")
            yJsonSchemaConstructionRejects("{\"${keyword}\":[true,{\"multipleOf\":0}]}")
        }
        for (keyword in ["$defs", "definitions", "dependentSchemas", "patternProperties", "properties"]) {
            yJsonSchemaConstructionRejects("{\"${keyword}\":5}")
            yJsonSchemaConstructionRejects("{\"${keyword}\":{\"unused\":5}}")
            yJsonSchemaConstructionRejects("{\"${keyword}\":{\"unused\":{\"uniqueItems\":\"yes\"}}}")
        }
        yJsonSchemaConstructionRejects(
            "{\"properties\":{\"a\":{\"allOf\":[{\"properties\":{\"b\":{\"maxItems\":-3}}}]}}}")
    }

    @TestCase
    func malformedResolvedSchemasAreRejectedBeforeValidation(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("urn:example:malformed", "{\"$defs\":{\"unused\":{\"multipleOf\":0}}}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
        let error = @AssertThrows[JsonException](
            JsonSchema.parse("{\"$ref\":\"urn:example:malformed\"}", config: config))
        @Expect(error.code, "json_error")
    }

    @TestCase
    func exactIntegerBoundsAndValidEmptyArraysKeepTheirSemantics(): Unit {
        let maximum = JsonSchema.parse("{\"minItems\":0,\"maxItems\":9223372036854775807}")
        @Expect(maximum.isValid(JsonNode.parse("[]")), true)
        let precise = JsonSchema.parse("{\"maxItems\":9007199254740993}")
        @Expect(precise.isValid(JsonNode.parse("[1]")), true)
        let exponent = JsonSchema.parse("{\"minItems\":2.0,\"maxItems\":2e0}")
        @Expect(exponent.isValid(JsonNode.parse("[1,2]")), true)
        @Expect(exponent.isValid(JsonNode.parse("[1]")), false)
        @Expect(exponent.isValid(JsonNode.parse("[1,2,3]")), false)
        @Expect(JsonSchema.parse("{\"required\":[]}").isValid(JsonNode.parse("{}")), true)
        @Expect(JsonSchema.parse("{\"enum\":[]}").isValid(JsonNode.parse("null")), false)
    }

    @TestCase
    func unknownKeywordsAndAnnotationsDoNotBecomeSubschemas(): Unit {
        let schema = JsonSchema.parse(
            "{\"type\":\"object\",\"required\":[\"name\"]," +
            "\"dependencies\":{\"name\":{\"minItems\":\"two\"}}," +
            "\"$comment\":17,\"deprecated\":\"yes\",\"readOnly\":null," +
            "\"x-shared\":{\"s\":{\"pattern\":42}},\"x-list\":[{\"uniqueItems\":\"x\"}]}")
        @Expect(schema.isValid(JsonNode.parse("{\"name\":\"value\"}")), true)
        @Expect(schema.isValid(JsonNode.parse("{}")), false)
    }

    @TestCase
    func booleanSchemasAndDeclaredDialectBehaviorArePreserved(): Unit {
        @Expect(JsonSchema.parse("true").isValid(JsonNode.parse("{\"a\":1}")), true)
        @Expect(JsonSchema.parse("false").isValid(JsonNode.parse("null")), false)
        @Expect(JsonSchema.parse(
            "{\"$schema\":\"https://json-schema.org/draft/2020-12/schema#\",\"type\":\"integer\"}")
            .isValid(JsonNode.parse("7")), true)
        let dialectError = @AssertThrows[JsonException](JsonSchema.parse(
            "{\"$schema\":\"http://json-schema.org/draft-07/schema#\"}"))
        @Expect(dialectError.code, "unsupported_schema_dialect")
        let registry = JsonSchemaRegistry()
        registry.register("urn:example:without-validation",
            "{\"$vocabulary\":{\"https://json-schema.org/draft/2020-12/vocab/core\":true}}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
        let schema = JsonSchema.parse(
            "{\"$schema\":\"urn:example:without-validation\",\"type\":\"string\",\"minimum\":10}",
            config: config)
        @Expect(schema.isValid(JsonNode.parse("1")), true)
    }

    @TestCase
    func unknownRequiredVocabularyIsRejectedAtResourceAdmission(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("urn:example:required",
            "{\"$vocabulary\":{\"https://json-schema.org/draft/2020-12/vocab/core\":true," +
            "\"urn:example:custom\":true}}")
        registry.register("urn:example:optional",
            "{\"$vocabulary\":{\"urn:example:custom\":false," +
            "\"https://json-schema.org/draft/2020-12/vocab/core\":true," +
            "\"https://json-schema.org/draft/2020-12/vocab/validation\":true}}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
        for (text in ["{\"$schema\":\"urn:example:required\"}",
            "{\"allOf\":[{\"$id\":\"urn:example:embedded#\",\"$schema\":\"urn:example:required\"}]}"]) {
            let error = @AssertThrows[JsonException](JsonSchema.parse(text, config: config))
            @Expect(error.code, "unsupported_schema_vocabulary")
            @Expect(error.message.contains("urn:example:custom"), true)
        }
        let optional = JsonSchema.parse(
            "{\"$schema\":\"urn:example:optional\",\"type\":\"integer\"}", config: config)
        @Expect(optional.isValid(JsonNode.int64(7)), true)
        @Expect(optional.isValid(JsonNode.string("7")), false)
    }

    @TestCase
    func coreDialectIgnoresValidationWithoutSkippingApplicators(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("urn:example:core-only",
            "{\"$vocabulary\":{\"https://json-schema.org/draft/2020-12/vocab/core\":true}}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
        let prefix = "{\"$schema\":\"urn:example:core-only\","
        let strings = JsonSchema.parse(prefix +
            "\"const\":\"fixed\",\"enum\":[\"fixed\"],\"minLength\":2,\"maxLength\":3,\"pattern\":\"^fixed$\"}",
            config: config)
        @Expect(strings.isValid(JsonNode.string("a")), true)
        @Expect(strings.isValid(JsonNode.string("longer")), true)
        let arrays = JsonSchema.parse(prefix +
            "\"minItems\":3,\"maxItems\":1,\"uniqueItems\":true,\"contains\":true,\"minContains\":3,\"maxContains\":1}",
            config: config)
        @Expect(arrays.isValid(JsonNode.parse("[1,1]")), true)
        let contains = JsonSchema.parse(prefix + "\"contains\":false,\"minContains\":0}", config: config)
        @Expect(contains.isValid(JsonNode.parse("[1]")), false)
        let objects = JsonSchema.parse(prefix +
            "\"minProperties\":2,\"maxProperties\":0,\"required\":[\"b\"]," +
            "\"dependentRequired\":{\"a\":[\"b\"]},\"properties\":{\"forbidden\":false}}", config: config)
        @Expect(objects.isValid(JsonNode.parse("{\"a\":1}")), true)
        @Expect(objects.isValid(JsonNode.parse("{\"forbidden\":1}")), false)
    }

    @TestCase
    func referenceCyclesUseResolvedTargetsAtTheSameInstanceLocation(): Unit {
        for (keyword in ["$ref", "$dynamicRef"]) {
            let nested = "{\"$defs\":{\"x\":{\"$id\":\"https://example.test/inner\"," +
                "\"$defs\":{\"x\":{\"type\":\"integer\"}},\"${keyword}\":\"#/$defs/x\"}}," +
                "\"${keyword}\":\"#/$defs/x\"}"
            let schema = JsonSchema.parse(nested)
            @Expect(schema.isValid(JsonNode.int64(7)), true)
            @Expect(schema.isValid(JsonNode.string("7")), false)
        }
        let cycle = JsonSchema.parse("{\"$id\":\"https://example.test/root\"," +
            "\"$defs\":{\"x\":{\"$anchor\":\"x\",\"$ref\":\"https://example.test/root#x\"}},\"$ref\":\"#/$defs/x\"}")
        let errors = cycle.validate(JsonNode.int64(7))
        @Expect(errors.size, 1)
        @Expect(errors[0].message.contains("cyclic $ref"), true)
    }

    @TestCase
    func schemaReferenceDecodesFragmentBeforeChoosingAnchorOrPointer(): Unit {
        for (fragment in ["#x", "#%78", "#%2F$defs%2Fa~1b"]) {
            let schema = JsonSchema.parse(
                "{\"$defs\":{\"a/b\":{\"$anchor\":\"x\",\"type\":\"integer\"}},\"$ref\":\"${fragment}\"}")
            @Expect(schema.isValid(JsonNode.int64(7)), true)
            let invalid = schema.validate(JsonNode.string("7"))
            @Assert(invalid.size, 1)
            @Expect(invalid[0].schemaPath.endsWith("/type"), true)
        }
        for (fragment in ["#%7", "#%ff", "#%2578"]) {
            let schema = JsonSchema.parse(
                "{\"$defs\":{\"a/b\":{\"$anchor\":\"x\",\"type\":\"integer\"}},\"$ref\":\"${fragment}\"}")
            let invalid = schema.validate(JsonNode.int64(7))
            @Assert(invalid.size, 1)
            @Expect(invalid[0].schemaPath, "#/$ref")
            @Expect(invalid[0].code, "schema_validation")
        }
    }

    @TestCase
    func evaluatedPropertiesFollowTheApplicatorResource(): Unit {
        let schema = JsonSchema.parse("{\"$id\":\"https://example.test/root\"," +
            "\"allOf\":[{\"$id\":\"inner\",\"$defs\":{\"x\":{\"properties\":{\"foo\":true}}}," +
            "\"$ref\":\"#/$defs/x\"}],\"unevaluatedProperties\":false}")
        @Expect(schema.isValid(JsonNode.parse("{\"foo\":1}")), true)
        @Expect(schema.isValid(JsonNode.parse("{\"foo\":1,\"extra\":2}")), false)
    }

    @TestCase
    func evaluatedItemsFollowTheApplicatorResource(): Unit {
        let schema = JsonSchema.parse("{\"$id\":\"https://example.test/root\"," +
            "\"allOf\":[{\"$id\":\"inner\",\"$defs\":{\"x\":{\"prefixItems\":[true]}}," +
            "\"$ref\":\"#/$defs/x\"}],\"unevaluatedItems\":false}")
        @Expect(schema.isValid(JsonNode.parse("[1]")), true)
        @Expect(schema.isValid(JsonNode.parse("[1,2]")), false)
    }

    @TestCase
    func relativeReferenceKeepsThePathlessBaseAuthority(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("https://example.test/child.json", "{\"type\":\"integer\"}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
        for (base in ["https://example.test", "https://example.test?return=/nested/"]) {
            let schema = JsonSchema.parse("{\"$id\":\"${base}\",\"$ref\":\"child.json\"}", config: config)
            @Expect(schema.isValid(JsonNode.int64(7)), true)
            @Expect(schema.isValid(JsonNode.string("7")), false)
        }
    }

    @TestCase
    func relativeResourceIdIsAppliedOnceForUriAndPointerReferences(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("https://example.test/sub/child.json", "{\"minimum\":1}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
        for (reference in ["./sub/schema.json", "#/$defs/nested"]) {
            let schema = JsonSchema.parse("{\"$id\":\"https://example.test/root.json\"," +
                "\"$defs\":{\"nested\":{\"$id\":\"./sub/schema.json\",\"$ref\":\"child.json\"}}," +
                "\"$ref\":\"${reference}\"}", config: config)
            @Expect(schema.isValid(JsonNode.int64(1)), true)
            let invalid = schema.validate(JsonNode.int64(0))
            @Assert(invalid.size, 1)
            @Expect(invalid[0].schemaPath, "https://example.test/sub/child.json/minimum")
        }
    }

    @TestCase
    func retrievedResourceUsesItsDeclaredRelativeIdForChildReferences(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("https://example.test/alias.json",
            "{\"$id\":\"./sub/schema.json\",\"$ref\":\"child.json\"}")
        registry.register("https://example.test/sub/child.json", "{\"type\":\"integer\"}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
        let schema = JsonSchema.parse("{\"$id\":\"https://example.test/root.json\",\"$ref\":\"alias.json\"}",
            config: config)
        @Expect(schema.isValid(JsonNode.int64(7)), true)
        @Expect(schema.isValid(JsonNode.string("7")), false)
    }

    @TestCase
    func networkPathReferenceInheritsSchemeButReplacesAuthority(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("https://other.example.test/schema.json?revision=1",
            "{\"$defs\":{\"integers\":{\"$anchor\":\"integer\",\"type\":\"integer\"}}}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
        let schema = JsonSchema.parse("{\"$id\":\"https://base.example.test/root.json\"," +
            "\"$ref\":\"//other.example.test/old/../schema.json?revision=1#integer\"}", config: config)
        @Expect(schema.isValid(JsonNode.int64(7)), true)
        @Expect(schema.isValid(JsonNode.string("7")), false)
    }

    @TestCase
    func builtInMetaschemaUsesTheResolvedReferenceUri(): Unit {
        for (uri in ["https://json-schema.org/draft/2020-12/schema",
            "//json-schema.org/draft/2020-12/schema#"]) {
            let schema = JsonSchema.parse("{\"$id\":\"https://example.test/root.json\",\"$ref\":\"${uri}\"}")
            @Expect(schema.isValid(JsonNode.parse("{\"type\":\"integer\"}")), true)
            @Expect(schema.isValid(JsonNode.parse("{\"type\":false}")), false)
        }
    }

    @TestCase
    func validationVocabularyFollowsTheActiveResource(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("urn:example:core-only",
            "{\"$vocabulary\":{\"https://json-schema.org/draft/2020-12/vocab/core\":true}}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
        let stock = "https://json-schema.org/draft/2020-12/schema"
        let stockChild = JsonSchema.parse("{\"$schema\":\"urn:example:core-only\"," +
            "\"allOf\":[{\"$id\":\"urn:example:stock\",\"$schema\":\"${stock}\",\"required\":[\"x\"]}]}", config: config)
        @Expect(stockChild.isValid(JsonNode.parse("{}")), false)
        @Expect(stockChild.isValid(JsonNode.parse("{\"x\":1}")), true)
        let coreChild = JsonSchema.parse("{\"allOf\":[{\"$id\":\"urn:example:core\"," +
            "\"$schema\":\"urn:example:core-only\",\"required\":[\"x\"]}]}", config: config)
        @Expect(coreChild.isValid(JsonNode.parse("{}")), true)
    }

    @TestCase
    func recursiveAnnotationsKeepTheChildInstanceLocation(): Unit {
        let schema = JsonSchema.parse("{\"$ref\":\"#/$defs/node\",\"$defs\":{\"node\":{\"$anchor\":\"node\"," +
            "\"properties\":{\"value\":true,\"child\":{\"allOf\":[{\"$ref\":\"#node\"}]," +
            "\"unevaluatedProperties\":false}}}}}")
        @Expect(schema.isValid(JsonNode.parse("{\"child\":{\"value\":1}}")), true)
        @Expect(schema.isValid(JsonNode.parse("{\"child\":{\"extra\":1}}")), false)
        let items = JsonSchema.parse("{\"$ref\":\"#/$defs/node\",\"$defs\":{\"node\":{\"$anchor\":\"node\"," +
            "\"prefixItems\":[{\"allOf\":[{\"$ref\":\"#node\"}],\"unevaluatedItems\":false}]}}}")
        @Expect(items.isValid(JsonNode.parse("[[[]]]")), true)
        @Expect(items.isValid(JsonNode.parse("[[[],0]]")), false)
    }

    @TestCase
    func annotationReplayDoesNotFollowDynamicCyclesForever(): Unit {
        let prefix = "{\"$id\":\"https://example.test/root\",\"allOf\":[{\"$id\":\"inner\"," +
            "\"$defs\":{\"x\":{\"$dynamicRef\":\"#/$defs/x\"}},\"$dynamicRef\":\"#/$defs/x\"}],"
        let config = JsonSchemaConfig(limits: JsonSchemaLimits(maxRefResolutions: 8))
        let properties = JsonSchema.parse(prefix + "\"properties\":{\"foo\":true},\"unevaluatedProperties\":false}",
            config: config)
        @Expect(properties.isValid(JsonNode.parse("{\"foo\":1}")), true)
        let items = JsonSchema.parse(prefix + "\"prefixItems\":[true],\"unevaluatedItems\":false}", config: config)
        @Expect(items.isValid(JsonNode.parse("[1]")), true)
    }

    @TestCase
    func revisitingReferenceWithANewDynamicBindingCanTerminate(): Unit {
        let schema = JsonSchema.parse("{\"$id\":\"https://example.test/root\",\"$ref\":\"#/$defs/t\"," +
            "\"$defs\":{\"t\":{\"if\":{\"$dynamicRef\":\"c#pick\"},\"then\":{\"type\":\"integer\"}," +
            "\"else\":{\"$ref\":\"b\"}},\"c\":{\"$id\":\"c\",\"$dynamicAnchor\":\"pick\",\"not\":true}," +
            "\"b\":{\"$id\":\"b\",\"$defs\":{\"pick\":{\"$dynamicAnchor\":\"pick\"}}," +
            "\"$ref\":\"https://example.test/root#/$defs/t\"}}}")
        @Expect(schema.isValid(JsonNode.int64(7)), true)
        @Expect(schema.isValid(JsonNode.string("7")), false)
    }

    @TestCase
    func encodedDynamicAnchorUsesTheOuterBinding(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("https://example.test/tree",
            "{\"$id\":\"https://example.test/tree\",\"$dynamicAnchor\":\"node\",\"type\":\"object\"," +
            "\"properties\":{\"children\":{\"items\":{\"$dynamicRef\":\"#%6Eode\"}}}}")
        let schema = JsonSchema.parse(
            "{\"$id\":\"https://example.test/strict\",\"$dynamicAnchor\":\"node\"," +
            "\"$ref\":\"https://example.test/tree\",\"required\":[\"tag\"]}",
            config: JsonSchemaConfig(resolver: Some<UriResolver>(registry)))
        @Expect(schema.isValid(JsonNode.parse("{\"tag\":1,\"children\":[{\"tag\":2}]}")), true)
        let invalid = schema.validate(JsonNode.parse("{\"tag\":1,\"children\":[{}]}"))
        @Assert(invalid.size, 1)
        @Expect(invalid[0].instancePath, "/children/0")
        @Expect(invalid[0].message.contains("tag"), true)
    }

    @TestCase
    func encodedDynamicAnchorReplaysOuterPropertyAndItemAnnotations(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("https://example.test/tree", """
        {"$id":"https://example.test/tree",
         "$defs":{"fallback":{"$dynamicAnchor":"node","properties":{"fallback":true},"prefixItems":[true]}},
         "properties":{"children":{"items":{"$dynamicRef":"#%6Eode",
                                            "unevaluatedProperties":false,"unevaluatedItems":false}}}}
        """)
        let schema = JsonSchema.parse("""
        {"$id":"https://example.test/outer",
         "$defs":{"override":{"$dynamicAnchor":"node","properties":{"tag":true},"prefixItems":[true,true]}},
         "$ref":"https://example.test/tree"}
        """, config: JsonSchemaConfig(resolver: Some<UriResolver>(registry)))
        @Expect(schema.isValid(JsonNode.parse("{\"children\":[{\"tag\":1},[1,2]]}")), true)
        @Expect(schema.isValid(JsonNode.parse("{\"children\":[{\"fallback\":1}]}")), false)
        @Expect(schema.isValid(JsonNode.parse("{\"children\":[[1,2,3]]}")), false)
    }

    @TestCase
    func absolutePathReferenceKeepsEmptySegments(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("https://example.test/a//child", "true")
        registry.register("https://example.test/a/child", "false")
        let schema = JsonSchema.parse("{\"$id\":\"https://example.test\",\"$ref\":\"/a//./child\"}",
            config: JsonSchemaConfig(resolver: Some<UriResolver>(registry)))
        @Expect(schema.isValid(JsonNode.int64(7)), true)
    }

    @TestCase
    func resolvedBooleanMetaschemaKeepsDefaultValidation(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("urn:example:meta", "true")
        let schema = JsonSchema.parse("{\"$schema\":\"urn:example:meta\",\"type\":\"integer\"}",
            config: JsonSchemaConfig(resolver: Some<UriResolver>(registry)))
        @Expect(schema.isValid(JsonNode.int64(7)), true)
        @Expect(schema.isValid(JsonNode.string("7")), false)
    }

    @TestCase
    func selfReferenceInResolvedResourceStopsAtTheFirstReentry(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("https://example.test/loop", "{\"$ref\":\"#\",\"type\":\"integer\"}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry),
            limits: JsonSchemaLimits(maxRefResolutions: 2))
        let schema = JsonSchema.parse("{\"$ref\":\"https://example.test/loop\"}", config: config)
        let errors = schema.validate(JsonNode.string("no"))
        @Expect(errors.size, 2)
        @Expect(errors[0].message.contains("cyclic $ref"), true)
        @Expect(errors[1].message.contains("expected type integer"), true)
    }

    @TestCase
    func annotationProbeKeepsTheDynamicSelfReferenceActive(): Unit {
        let config = JsonSchemaConfig(limits: JsonSchemaLimits(maxRefResolutions: 8))
        let objects = JsonSchema.parse("{\"$dynamicRef\":\"#\",\"unevaluatedProperties\":false}", config: config)
        @Expect(objects.isValid(JsonNode.parse("{}")), true)
        @Expect(objects.isValid(JsonNode.parse("{\"extra\":1}")), false)
        let arrays = JsonSchema.parse("{\"$dynamicRef\":\"#\",\"unevaluatedItems\":false}", config: config)
        @Expect(arrays.isValid(JsonNode.parse("[]")), true)
        @Expect(arrays.isValid(JsonNode.parse("[1]")), false)
    }

    @TestCase
    func retrievalAliasAndCanonicalUriShareTheSameReferenceCycle(): Unit {
        let registry = JsonSchemaRegistry()
        registry.register("https://example.test/schema",
            "{\"$id\":\"https://example.test/canonical/schema\",\"$defs\":{\"t\":{\"$anchor\":\"t\"," +
            "\"$ref\":\"https://example.test/canonical/schema#t\"}}}")
        let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry),
            limits: JsonSchemaLimits(maxRefResolutions: 2))
        let schema = JsonSchema.parse("{\"$ref\":\"https://example.test/schema#t\"}", config: config)
        let invalid = schema.validate(JsonNode.int64(7))
        @Assert(invalid.size, 1)
        @Expect(invalid[0].message.contains("cyclic $ref"), true)
    }

    @TestCase
    func constructionChecksPreserveSupportedConstraintEvaluation(): Unit {
        let arrays = JsonSchema.parse("{\"minItems\":2,\"maxItems\":3,\"uniqueItems\":true}")
        @Expect(arrays.isValid(JsonNode.parse("[1,2]")), true)
        @Expect(arrays.isValid(JsonNode.parse("[1,1]")), false)
        @Expect(arrays.isValid(JsonNode.parse("[1]")), false)
        @Expect(arrays.isValid(JsonNode.parse("[1,2,3,4]")), false)
        let numbers = JsonSchema.parse("{\"multipleOf\":0.5,\"exclusiveMinimum\":0,\"exclusiveMaximum\":10}")
        @Expect(numbers.isValid(JsonNode.parse("1.5")), true)
        @Expect(numbers.isValid(JsonNode.parse("0")), false)
        @Expect(numbers.isValid(JsonNode.parse("10")), false)
        @Expect(numbers.isValid(JsonNode.parse("1.2")), false)
        let objects = JsonSchema.parse("{\"minProperties\":1,\"maxProperties\":2}")
        @Expect(objects.isValid(JsonNode.parse("{\"a\":1}")), true)
        @Expect(objects.isValid(JsonNode.parse("{}")), false)
        @Expect(objects.isValid(JsonNode.parse("{\"a\":1,\"b\":2,\"c\":3}")), false)
        let dependencies = JsonSchema.parse("{\"dependentRequired\":{\"a\":[\"b\"]}}")
        @Expect(dependencies.isValid(JsonNode.parse("{\"a\":1,\"b\":2}")), true)
        @Expect(dependencies.isValid(JsonNode.parse("{\"a\":1}")), false)
    }
}
