/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_codec_consumer

import oros.json.*

import oros_json_macros.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func generateLargeArray(count: Int64): String {
    let text = StringBuilder("[")
    for (i in 0..count) {
        if (i > 0) { text.append(",") }
        text.append(i.toString())
    }
    text.append("]")
    text.toString()
}

func yJsonGeneratedRegressionBytes(text: String): Array<Byte> { unsafe { text.rawData() } }
func yJsonGeneratedRegressionThrows(action: () -> Unit): Bool {
    try { action(); false } catch (_: JsonException) { true }
}

@JsonCodec
public class ScalarScratchDefaults {
    public var enabled: Bool = true
    public var i8: Int8 = Int8(7)
    public var i16: Int16 = Int16(7)
    public var i32: Int32 = Int32(7)
    public var i64: Int64 = Int64(7)
    public var u8: UInt8 = UInt8(7)
    public var u16: UInt16 = UInt16(7)
    public var u32: UInt32 = UInt32(7)
    public var u64: UInt64 = UInt64(7)
    public var f16: Float16 = Float16(7)
    public var f32: Float32 = Float32(7)
    public var f64: Float64 = Float64(7)

    public init() {}
}

@JsonCodec
public class AliasRecord {
    @JsonAlias["legacy_id"]
    public let id: Int64
    public var label: String = ""

    public init(id: Int64) {
        this.id = id
    }
}

@JsonCodec
class CompactDepthLeaf {
    public var value: Int64 = 1

    public init() {}
}

@JsonCodec
class CompactDepthParent {
    public var child: CompactDepthLeaf = CompactDepthLeaf()

    public init() {}
}

@Test
class YJsonGeneratedRegressionTest {
    @TestCase
    func generatedFastDecodeRejectsMalformedUnknownKeys(): Unit {
        let control: Array<Byte> = [b'{', b'"', 0x01u8, b'"', b':', b'0', b'}']
        let controlError = @AssertThrows[JsonException](YJson.fromJson(control, codec: PersonJson))
        @Expect(controlError.code, "parse_error")
        @Expect(controlError.location.getOrThrow().byteOffset >= 0)

        let invalidUtf8: Array<Byte> = [b'{', b'"', 0xC3u8, b'(', b'"', b':', b'0', b'}']
        let utf8Error = @AssertThrows[JsonException](YJson.fromJson(invalidUtf8, codec: PersonJson))
        @Expect(utf8Error.code, "parse_error")
        @Expect(utf8Error.location.getOrThrow().byteOffset >= 0)
    }

    @TestCase
    func generatedUnknownFieldSkipCannotBypassDepthBudget(): Unit {
        let semanticError = @AssertThrows[JsonException](YJson.fromJson("{\"unknown\":[[]]}", codec: PersonJson, options: JsonReadOptions(maxDepth: 2)))
        @Expect(semanticError.code, "max_depth")

        let text = StringBuilder("{\"unknown\":")
        for (_ in 0..256) { text.append("[") }
        text.append("0")
        for (_ in 0..256) { text.append("]") }
        text.append("}")
        let fastError = @AssertThrows[JsonException](
            YJson.fromJson(text.toString(), codec: PersonJson))
        @Expect(fastError.code, "max_depth")
    }
    @TestCase
    func typedFacadePreservesStringBytesAndOptionsSemantics(): Unit {
        let compact = "{\"profile_id\":7,\"alias\":\"fast\",\"level\":3}"
        let fromString = YJson.fromJson(compact, codec: ProfileRecordJson)
        let fromBytes = YJson.fromJson(yJsonGeneratedRegressionBytes(compact), codec: ProfileRecordJson)
        @Expect(fromString.id, 7)
        @Expect(fromString.alias, "fast")
        @Expect(fromString.level, Int32(3))
        @Expect(fromBytes.id, 7)
        @Expect(fromBytes.alias, "fast")
        @Expect(fromBytes.level, Int32(3))

        let unknownError = @AssertThrows[JsonException](YJson.fromJson(
            "{\"profile_id\":7,\"alias\":\"fast\",\"level\":3,\"extra\":1}",
            codec: ProfileRecordJson,
            options: JsonReadOptions(unknownFieldPolicy: JsonUnknownFieldPolicy.Reject)
        ))
        @Expect(unknownError.code, "unknown_field")
    }

    @TestCase
    func generatedOrderedFastReaderFallsBackForAliasesAndEscapedNames(): Unit {
        let aliasText = "{\"legacy_id\":7,\"label\":\"legacy\"}"
        let escapedText = "{\"\\u0069d\":8,\"label\":\"escaped\"}"
        let fromAlias = YJson.fromJson(aliasText, codec: AliasRecordJson)
        let fromEscapedBytes = YJson.fromJson(yJsonGeneratedRegressionBytes(escapedText), codec: AliasRecordJson)
        @Expect(fromAlias.id, 7)
        @Expect(fromAlias.label, "legacy")
        @Expect(fromEscapedBytes.id, 8)
        @Expect(fromEscapedBytes.label, "escaped")
    }

    @TestCase
    func generatedScalarScratchKeepsDefaultsAndBothInputKinds(): Unit {
        let defaults = YJson.fromJson("{}", codec: ScalarScratchDefaultsJson)
        @Expect(defaults.enabled)
        @Expect(defaults.i64, 7)
        @Expect(defaults.u64, UInt64(7))
        @Expect(defaults.f64, Float64(7))

        let text = "{" +
            "\"enabled\":false,\"i8\":-8,\"i16\":-16,\"i32\":-32,\"i64\":-64," +
            "\"u8\":8,\"u16\":16,\"u32\":32,\"u64\":64," +
            "\"f16\":1.5,\"f32\":2.5,\"f64\":3.5}"
        let fromString = YJson.fromJson(text, codec: ScalarScratchDefaultsJson)
        let fromBytes = YJson.fromJson(yJsonGeneratedRegressionBytes(text), codec: ScalarScratchDefaultsJson)
        @Expect(!fromString.enabled)
        @Expect(fromString.i8, Int8(-8))
        @Expect(fromString.i16, Int16(-16))
        @Expect(fromString.i32, Int32(-32))
        @Expect(fromString.i64, Int64(-64))
        @Expect(fromString.u8, UInt8(8))
        @Expect(fromString.u16, UInt16(16))
        @Expect(fromString.u32, UInt32(32))
        @Expect(fromString.u64, UInt64(64))
        @Expect(fromString.f16, Float16(1.5))
        @Expect(fromString.f32, Float32(2.5))
        @Expect(fromString.f64, Float64(3.5))
        @Expect(fromBytes.i64, fromString.i64)
        @Expect(fromBytes.u64, fromString.u64)
        @Expect(fromBytes.f64, fromString.f64)

        let duplicate = YJson.fromJson("{\"i64\":1,\"i64\":2}", codec: ScalarScratchDefaultsJson,
            options: JsonReadOptions(duplicateKeyPolicy: LastWins))
        @Expect(duplicate.i64, 2)
        @AssertThrows[JsonException](YJson.fromJson("{\"i64\":1,\"i64\":2}", codec: ScalarScratchDefaultsJson, options: JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.Reject)))
    }

    @TestCase
    func generatedFastReaderHandlesWhitespaceAfterFieldColon(): Unit {
        let decoded = YJson.fromJson("{\"user_id\": 42, \"name\": \"Lin\", \"age\": 28, \"tags\": [\"cangjie\", \"json\"], \"scores\": {\"math\": 95}, \"address\": {\"street_name\": \"Nanshan Road\", \"zipcode\": 518000}, \"nick\": null}", codec: PersonJson)
        @Expect(decoded.id, 42)
        @Expect(decoded.name, "Lin")
        @Expect(decoded.scores["math"], 95)
        @Expect(decoded.address.zipcode, 518000)
    }
    @TestCase
    func genericFastMapReaderPreservesEscapedNamesAndWhitespace(): Unit {
        let text = "{\"group\\u005f0\" : [ { \"profile_id\" : 7, \"alias\" : \"fast\", \"level\" : 3 } ], " +
            "\"group_1\" : [{\"profile_id\":8,\"alias\":\"second\",\"level\":4}]}"
        let codec = JsonCodecs.stringMap(JsonCodecs.arrayList(ProfileRecordJson))
        let fromString = YJson.fromJson(text, codec: codec)
        let fromBytes = YJson.fromJson(yJsonGeneratedRegressionBytes(text), codec: codec)
        @Expect(fromString["group_0"][0].id, 7)
        @Expect(fromString["group_0"][0].alias, "fast")
        @Expect(fromString["group_1"][0].level, 4)
        @Expect(fromBytes["group_0"][0].id, 7)
        @Expect(fromBytes["group_1"][0].alias, "second")
        let leadingZeroError = @AssertThrows[JsonException](
            YJson.fromJson("{\"profile_id\":01,\"alias\":\"fast\",\"level\":3}", codec: ProfileRecordJson)
        )
        @Expect(leadingZeroError.code, "parse_error")
        let malformedNameError = @AssertThrows[JsonException](
            YJson.fromJson("{broken:[]}", codec: codec)
        )
        @Expect(malformedNameError.code, "parse_error")
        let emptyNameReader = JsonFastReader("")
        let emptyNameError = @AssertThrows[JsonException](
            emptyNameReader.readRawName(true)
        )
        @Expect(emptyNameError.code, "parse_error")
        let unterminatedNameError = @AssertThrows[JsonException](
            YJson.fromJson("{\"broken:[]", codec: codec)
        )
        @Expect(unterminatedNameError.code, "parse_error")
        let unterminatedNameReader = JsonFastReader("{\"broken")
        unterminatedNameReader.startRawObject()
        let directUnterminatedError = @AssertThrows[JsonException](
            unterminatedNameReader.readRawName(true)
        )
        @Expect(directUnterminatedError.code, "parse_error")
        let fastNameReader = JsonFastReader("{\"fast\":1}")
        fastNameReader.startRawObject()
        @Expect(fastNameReader.readRawNameFast(true), "fast")
        @Expect(fastNameReader.readRawInt64(), 1)
        fastNameReader.endRawObject()
        fastNameReader.expectEnd()
    }


    @TestCase
    func directDecodeUsesPublicMemoryStreamFastPath(): Unit {
        let encoded = YJson.toJsonBytes(samplePerson(), codec: PersonJson)
        let decoded = YJson.fromJson(YJsonByteArrayInputStream(encoded), codec: PersonJson)
        @Expect(decoded.id, 42)
        @Expect(decoded.tags[2], "reflect")
        @Expect(decoded.address.zipcode, 518000)
    }

    @TestCase
    func directDecodeKeepsIncrementalFallbackForChunkedStreams(): Unit {
        let encoded = YJson.toJson(samplePerson(), codec: PersonJson)
        let decoded = YJson.fromJson(FixedChunkInputStream(encoded, 1), codec: PersonJson)
        @Expect(decoded.id, 42)
        @Expect(decoded.scores["english"], 88)
        @Expect(decoded.address.street, "Nanshan Road")
    }

    @TestCase
    func providerStreamConveniencesUsePureBackendByDefault(): Unit {
        let output = YJsonMemoryOutputStream()
        YJson.writeJson(samplePerson(), output)
        let decoded = YJson.fromJson<Person>(YJsonByteArrayInputStream(output.toByteArray()))
        @Expect(decoded.id, 42)
        @Expect(decoded.address.zipcode, 518000)
    }

    @TestCase
    func streamCallsIsolateConfigFailureAndPathState(): Unit {
        let limited = JsonReadOptions(maxStringBytes: 2)
        let error = @AssertThrows[JsonException](YJson.fromJson(FixedChunkInputStream("\"abcd\"", 1), codec: JsonCodecs.string, options: limited))
        @Expect(error.code, "string_too_large")

        @Expect(YJson.fromJson(FixedChunkInputStream("\"ok after failure\"", 1), codec: JsonCodecs.string), "ok after failure")

        let rejectUnknown = JsonReadOptions(unknownFieldPolicy: JsonUnknownFieldPolicy.Reject)
        let withUnknown = "{" +
            "\"unknown\":1,\"user_id\":42,\"name\":\"Lin\",\"age\":28," +
            "\"tags\":[\"cangjie\"],\"scores\":{\"math\":95}," +
            "\"address\":{\"street_name\":\"Nanshan Road\",\"zipcode\":518000}," +
            "\"nick\":null}"
        @AssertThrows[JsonException](YJson.fromJson(YJsonByteArrayInputStream(withUnknown), codec: PersonJson, options: rejectUnknown))
        @Expect(YJson.fromJson(YJsonByteArrayInputStream(withUnknown), codec: PersonJson).id, 42)
    }

    @TestCase
    func publicWriterTargetsAreByteIdenticalForEveryOutputProfile(): Unit {
        let codec = JsonCodecs.arrayList(ProfileRecordJson)
        let values = ArrayList<ProfileRecord>()
        values.add(makeProfileRecord(-7, "quote\"slash\\line\n<tag>", -3))
        values.add(makeProfileRecord(9, "仓颉😀", 11))
        let configs = [
            JsonWriteOptions.compact,
            JsonWriteOptions.pretty(),
            JsonWriteOptions(indent: "\t"),
            JsonWriteOptions(htmlSafe: true)
        ]
        for (config in configs) {
            let stringOutput = YJson.toJson(values, codec: codec, options: config)
            let byteOutput = String.fromUtf8(YJson.toJsonBytes(values, codec: codec, options: config))
            let stream = YJsonMemoryOutputStream()
            YJson.writeJson(values, stream, codec: codec, options: config)
            @Expect(byteOutput, stringOutput)
            @Expect(stream.toUtf8String(), stringOutput)
            @Expect(YJson.fromJson(stringOutput, codec: codec)[1].alias, "仓颉😀")
        }
    }

    @TestCase
    func generatedDefaultPrettyWriterMatchesGenericPrettyOutput(): Unit {
        let person = samplePerson()
        let fastPretty = YJson.toJson(person, codec: PersonJson, options: JsonWriteOptions.pretty())
        let genericPrettyOut = YJsonMemoryOutputStream()
        YJson.writeJson(person, genericPrettyOut, codec: PersonJson, options: JsonWriteOptions.pretty())
        @Expect(fastPretty, genericPrettyOut.toUtf8String())
        @Expect(fastPretty.contains("\n  \"user_id\": 42"))
        @Expect(fastPretty.contains("\n  \"tags\": [\n    \"cangjie\",\n    \"json\",\n    \"reflect\"\n  ]"))
        @Expect(fastPretty.contains("\n    \"math\": 95"))
        @Expect(fastPretty.contains("\n    \"english\": 88"))
        @Expect(fastPretty.contains("\n  \"address\": {\n    \"street_name\": \"Nanshan Road\",\n    \"zipcode\": 518000\n  }"))
        @Expect(fastPretty.contains("\n  \"nick\": null"))
        let decoded = YJson.fromJson(fastPretty, codec: PersonJson)
        @Expect(decoded.address.zipcode, person.address.zipcode)
        @Expect(decoded.tags[2], "reflect")
        @Expect(decoded.scores["english"], 88)
        match (decoded.nick) {
            case Some(_) => @Expect(false)
            case None => @Expect(true)
        }
    }

    @TestCase
    func generatedCompactRawRecordPreservesTargetsConfigAndDepthPath(): Unit {
        let profile = makeProfileRecord(-7, "quote\"slash\\line\n<tag>", -3)
        let expected = "{\"profile_id\":-7,\"alias\":\"quote\\\"slash\\\\line\\n<tag>\",\"level\":-3}"
        @Expect(YJson.toJson(profile, codec: ProfileRecordJson), expected)
        @Expect(String.fromUtf8(YJson.toJsonBytes(profile, codec: ProfileRecordJson)), expected)
        let output = YJsonMemoryOutputStream()
        YJson.writeJson(profile, output, codec: ProfileRecordJson)
        @Expect(output.toUtf8String(), expected)

        let pretty = YJson.toJson(profile, codec: ProfileRecordJson, options: JsonWriteOptions.pretty())
        @Expect(pretty.contains("\n  \"profile_id\": -7"))
        @Expect(YJson.fromJson(pretty, codec: ProfileRecordJson).alias, profile.alias)
        let htmlSafe = YJson.toJson(profile, codec: ProfileRecordJson, options: JsonWriteOptions(htmlSafe: true))
        @Expect(htmlSafe.contains("\\u003ctag\\u003e"))
        let custom = YJson.toJson(profile, codec: ProfileRecordJson, options: JsonWriteOptions(indent: "\t"))
        @Expect(custom.contains("\n\t\"alias\": "))
        @Expect(YJson.fromJson(custom, codec: ProfileRecordJson).alias, profile.alias)

        let profiles = ArrayList<ProfileRecord>()
        profiles.add(profile)
        let codec = JsonCodecs.arrayList(ProfileRecordJson)
        let depthError = @AssertThrows[JsonException](YJson.toJson(profiles, codec: codec, options: JsonWriteOptions(maxDepth: 1)))
        @Expect(depthError.code, "max_depth")
        @Expect(depthError.path, "/0")
        @Expect(YJson.fromJson(YJson.toJson(profiles, codec: codec, options: JsonWriteOptions(maxDepth: 2)), codec: codec)[0].alias, profile.alias)

        let profilesByName = HashMap<String, ArrayList<ProfileRecord>>()
        profilesByName["group"] = profiles
        let nested = ArrayList<HashMap<String, ArrayList<ProfileRecord>>>()
        nested.add(profilesByName)
        let nestedCodec = JsonCodecs.arrayList(JsonCodecs.stringMap(JsonCodecs.arrayList(ProfileRecordJson)))
        let nestedExpected = "[{\"group\":[${expected}]}]"
        @Expect(YJson.toJson(nested, codec: nestedCodec), nestedExpected)
        @Expect(String.fromUtf8(YJson.toJsonBytes(nested, codec: nestedCodec)), nestedExpected)
        let nestedOutput = YJsonMemoryOutputStream()
        YJson.writeJson(nested, nestedOutput, codec: nestedCodec)
        @Expect(nestedOutput.toUtf8String(), nestedExpected)
        let nestedPretty = YJson.toJson(nested, codec: nestedCodec, options: JsonWriteOptions.pretty())
        @Expect(YJson.fromJson(nestedPretty, codec: nestedCodec)[0]["group"][0].alias, profile.alias)
        let nestedDepthError = @AssertThrows[JsonException](YJson.toJson(nested, codec: nestedCodec, options: JsonWriteOptions(maxDepth: 3)))
        @Expect(nestedDepthError.code, "max_depth")
        @Expect(nestedDepthError.path, "/0/group/0")
        @Expect(YJson.fromJson(YJson.toJson(nested, codec: nestedCodec, options: JsonWriteOptions(maxDepth: 4)), codec: nestedCodec)[0]["group"][0].id, profile.id)

        let profileArrayCodec = JsonCodecs.array(ProfileRecordJson)
        @Expect(YJson.toJson(profiles.toArray(), codec: profileArrayCodec), "[${expected}]")
        let profileOptionCodec = JsonCodecs.option(ProfileRecordJson)
        @Expect(YJson.toJson(Some(profile), codec: profileOptionCodec), expected)
        @Expect(YJson.toJson(None<ProfileRecord>, codec: profileOptionCodec), "null")
    }

    @TestCase
    func generatedCompactConcreteChildPreservesWriteDepthPath(): Unit {
        let value = CompactDepthParent()
        let depthError = @AssertThrows[JsonException](
            YJson.toJson(value, codec: CompactDepthParentJson,
                options: JsonWriteOptions(maxDepth: 1)))
        @Expect(depthError.code, "max_depth")
        @Expect(depthError.path, "/child")
        @Expect(
            YJson.toJson(value, codec: CompactDepthParentJson,
                options: JsonWriteOptions(maxDepth: 2)),
            "{\"child\":{\"value\":1}}")
    }

    @TestCase
    func astDefaultPrettyPersonStringifyRoundtrips(): Unit {
        let person = samplePerson()
        let personAst = JsonNode.parse(YJson.toJson(person, codec: PersonJson))
        let pretty = (personAst).toJson(options: JsonWriteOptions.pretty())
        @Expect(pretty.contains("\n  \"user_id\": 42"))
        @Expect(pretty.contains("\n  \"tags\": [\n    \"cangjie\",\n    \"json\",\n    \"reflect\"\n  ]"))
        @Expect(pretty.contains("\n  \"address\": {\n    \"street_name\": \"Nanshan Road\",\n    \"zipcode\": 518000\n  }"))
        let decoded = YJson.fromJson(pretty, codec: PersonJson)
        @Expect(decoded.id, person.id)
        @Expect(decoded.name, person.name)
        @Expect(decoded.address.zipcode, person.address.zipcode)
        @Expect(decoded.tags[2], "reflect")
        @Expect(decoded.scores["english"], 88)
    }

    @TestCase
    func genericCollectionCodecsPreserveFastReaderPath(): Unit {
        let profileArrayCodec = JsonCodecs.array(ProfileRecordJson)
        let profileListCodec = JsonCodecs.arrayList(ProfileRecordJson)
        let int64MapCodec = JsonCodecs.stringMap(JsonCodecs.int64)
        let profileMapCodec = JsonCodecs.stringMap(ProfileRecordJson)
        let nestedCodec = nestedProfilesJson()
        let optionCodec = JsonCodecs.option(ProfileRecordJson)

        @Expect(isFastCodec<Array<ProfileRecord>>(profileArrayCodec))
        @Expect(isFastCodec<ArrayList<ProfileRecord>>(profileListCodec))
        @Expect(isFastCodec<HashMap<String, Int64>>(int64MapCodec))
        @Expect(isFastCodec<HashMap<String, ProfileRecord>>(profileMapCodec))
        @Expect(isFastCodec<ArrayList<HashMap<String, ArrayList<ProfileRecord>>>>(nestedCodec))
        @Expect(isFastCodec<Option<ProfileRecord>>(optionCodec))

        let emptyProfiles = YJson.fromJson("[ ]", codec: profileListCodec)
        let emptyProfilesAgain = YJson.fromJson(yJsonGeneratedRegressionBytes("[]"), codec: profileListCodec)
        emptyProfiles.add(makeProfileRecord(1, "fresh", 1))
        @Expect(emptyProfilesAgain.isEmpty())
        @Expect(YJson.fromJson("[ ]", codec: profileArrayCodec).size, 0)
        @Expect(YJson.fromJson(yJsonGeneratedRegressionBytes("[]"), codec: profileArrayCodec).size, 0)

        let emptyProfilesByName = YJson.fromJson("{ }", codec: profileMapCodec)
        let emptyProfilesByNameAgain = YJson.fromJson(yJsonGeneratedRegressionBytes("{}"), codec: profileMapCodec)
        emptyProfilesByName["fresh"] = makeProfileRecord(1, "fresh", 1)
        @Expect(emptyProfilesByNameAgain.isEmpty())

        let profiles = sampleLargeProfileRecords(count: 3)
        let encodedProfiles = YJson.toJson(profiles, codec: profileListCodec)
        let decodedProfiles = YJson.fromJson(encodedProfiles, codec: profileListCodec)
        let decodedProfileBytes = YJson.fromJson(yJsonGeneratedRegressionBytes(encodedProfiles), codec: profileListCodec)
        @Expect(decodedProfiles.size, 3)
        @Expect(decodedProfiles[2].alias, "alias-2-json-escape")
        @Expect(decodedProfileBytes[1].id, profiles[1].id)

        let profileArray = profiles.toArray()
        let encodedProfileArray = YJson.toJson(profileArray, codec: profileArrayCodec)
        let decodedProfileArray = YJson.fromJson(yJsonGeneratedRegressionBytes(encodedProfileArray), codec: profileArrayCodec)
        @Expect(decodedProfileArray.size, 3)
        @Expect(decodedProfileArray[2].alias, "alias-2-json-escape")

        let profilesByName = HashMap<String, ProfileRecord>()
        profilesByName["ascii"] = profiles[0]
        profilesByName["仓颉\"key"] = profiles[1]
        let encodedProfilesByName = YJson.toJson(profilesByName, codec: profileMapCodec)
        let decodedProfilesByName = YJson.fromJson(yJsonGeneratedRegressionBytes(encodedProfilesByName), codec: profileMapCodec)
        @Expect(decodedProfilesByName["ascii"].id, profiles[0].id)
        @Expect(decodedProfilesByName["仓颉\"key"].alias, profiles[1].alias)

        try {
            let _ = YJson.fromJson("[{\"profile_id\":1,\"alias\":\"ok\",\"level\":1},{}]", codec: profileListCodec)
            throw JsonException("expected generic array item failure")
        } catch (error: JsonException) {
            @Expect(error.code, "missing_field")
            @Expect(error.path, "/1")
        }

        try {
            let _ = YJson.fromJson(yJsonGeneratedRegressionBytes("{\"ok\":{\"profile_id\":1,\"alias\":\"ok\",\"level\":1},\"broken\":{}}"), codec: profileMapCodec)
            throw JsonException("expected generic map value failure")
        } catch (error: JsonException) {
            @Expect(error.code, "missing_field")
            @Expect(error.path, "/broken")
        }

        let values = sampleLargeInt64Map(count: 3)
        let decodedValues = YJson.fromJson(YJson.toJson(values, codec: int64MapCodec), codec: int64MapCodec)
        @Expect(decodedValues["metric_2"], 37)

        let nested = sampleDeepNestedProfiles(groupCount: 2, recordCount: 2)
        let encodedNested = YJson.toJson(nested, codec: nestedCodec)
        let decodedNested = YJson.fromJson(encodedNested, codec: nestedCodec)
        let decodedNestedBytes = YJson.fromJson(yJsonGeneratedRegressionBytes(encodedNested), codec: nestedCodec)
        @Expect(decodedNested[1]["group_1"][1].id, 101)
        @Expect(decodedNestedBytes[1]["group_1"][1].id, 101)
    }

    @TestCase
    func rootCollectionCapacitySamplingPreservesEveryJsonShape(): Unit {
        let stringJson = StringBuilder("[")
        for (index in 0..96) {
            if (index > 0) { stringJson.append(",") }
            stringJson.append("\"segment-${index},\\\\nvalue-with-a-long-tail\"")
        }
        stringJson.append("]")
        let strings = YJson.fromJson(stringJson.toString(), codec: JsonCodecs.arrayList(JsonCodecs.string))
        @Expect(strings.size, 96)
        @Expect(strings[95].contains("segment-95,"))

        let nestedJson = StringBuilder("[")
        for (index in 0..7000) {
            if (index > 0) { nestedJson.append(",") }
            nestedJson.append("[${index},${index + 1}]")
        }
        nestedJson.append("]")
        let nestedCodec = JsonCodecs.arrayList(JsonCodecs.arrayList(JsonCodecs.int64))
        let nested = YJson.fromJson(nestedJson.toString(), codec: nestedCodec)
        @Expect(nested.size, 7000)
        @Expect(nested[6999][1], 7000)

        let intListCodec = JsonCodecs.arrayList(JsonCodecs.int64)
        let dense = YJson.fromJson(generateLargeArray(5000), codec: intListCodec)
        @Expect(dense.size, 5000)

        let profiles = sampleLargeProfileRecords(count: 96)
        let profileListCodec = JsonCodecs.arrayList(ProfileRecordJson)
        let decodedProfiles = YJson.fromJson(YJson.toJson(profiles, codec: profileListCodec), codec: profileListCodec)
        @Expect(decodedProfiles.size, 96)
        @Expect(decodedProfiles[95].id, profiles[95].id)

        let oneLargeString = StringBuilder("[\"")
        for (_ in 0..3200) { oneLargeString.append("a") }
        oneLargeString.append("\"]")
        @Expect(YJson.fromJson(oneLargeString.toString(), codec: JsonCodecs.arrayList(JsonCodecs.string))[0].size, 3200)

        let oneHugeString = StringBuilder("[\"")
        for (_ in 0..70000) { oneHugeString.append("b") }
        oneHugeString.append("\"]")
        @Expect(YJson.fromJson(oneHugeString.toString(), codec: JsonCodecs.arrayList(JsonCodecs.string))[0].size, 70000)

        let trailingSpace = StringBuilder("[1]")
        for (_ in 0..3200) { trailingSpace.append(" ") }
        let single = YJson.fromJson(trailingSpace.toString(), codec: intListCodec)
        @Expect(single.size, 1)
        @Expect(single[0], 1)

        let fourWithTrailingSpace = StringBuilder("[1,2,3,4]")
        for (_ in 0..3200) { fourWithTrailingSpace.append(" ") }
        @Expect(YJson.fromJson(fourWithTrailingSpace.toString(), codec: intListCodec).size, 4)

        let invalidClose = StringBuilder("[}")
        for (_ in 0..3200) { invalidClose.append(" ") }
        @AssertThrows[JsonException](YJson.fromJson(invalidClose.toString(), codec: intListCodec))

        @Expect(YJson.fromJson("[1,2]", codec: intListCodec).size, 2)
    }

    @TestCase
    func generatedArrayListFastReaderFallsBackForWhitespaceArrays(): Unit {
        let profileListCodec = JsonCodecs.arrayList(ProfileRecordJson)
        let decoded = YJson.fromJson("[\n" +
                "  {\"profile_id\":1,\"alias\":\"one\",\"level\":7},\n" +
                "  {\"profile_id\":2,\"alias\":\"two\",\"level\":8}\n" +
            "]", codec: profileListCodec)
        @Expect(decoded.size, 2)
        @Expect(decoded[1].alias, "two")
    }

    @TestCase
    func orderedFastReaderKeepsDuplicateTrailingFieldSemantics(): Unit {
        let decoded = YJson.fromJson("{\"profile_id\":1,\"alias\":\"first\",\"level\":7,\"alias\":\"second\"}", codec: ProfileRecordJson,
            options: JsonReadOptions(duplicateKeyPolicy: LastWins))
        @Expect(decoded.alias, "second")
    }

    @TestCase
    func generatedPersonFastReaderKeepsReorderedAndUnknownSemantics(): Unit {
        let reversedWithDuplicateTail = "{" +
            "\"nick\":null," +
            "\"address\":{\"zipcode\":518000,\"street_name\":\"Nanshan Road\"}," +
            "\"scores\":{\"english\":88,\"math\":95}," +
            "\"tags\":[\"cangjie\",\"json\",\"reflect\"]," +
            "\"age\":28," +
            "\"name\":\"Lin\"," +
            "\"user_id\":42," +
            "\"name\":\"Last\"}"
        let decodedDuplicate = YJson.fromJson(reversedWithDuplicateTail, codec: PersonJson,
            options: JsonReadOptions(duplicateKeyPolicy: LastWins))
        @Expect(decodedDuplicate.id, 42)
        @Expect(decodedDuplicate.name, "Last")
        @Expect(decodedDuplicate.scores["english"], 88)

        let unknownGaps = "{" +
            "\"user_id\":42," +
            "\"unknownObject\":{\"left\":[1,{\"deep\":\"x\\\"y\"}],\"right\":{\"enabled\":true}}," +
            "\"name\":\"Lin\"," +
            "\"age\":28," +
            "\"tags\":[\"cangjie\",\"json\",\"reflect\"]," +
            "\"scores\":{\"math\":95,\"english\":88}," +
            "\"address\":{\"street_name\":\"Nanshan Road\",\"zipcode\":518000,\"ignored\":true}," +
            "\"unknownArray\":[{\"x\":1},null,false]," +
            "\"unknownString\":\"left\\\"mid\\\\tail\"," +
            "\"nick\":null}"
        let decodedUnknown = YJson.fromJson(unknownGaps, codec: PersonJson)
        @Expect(decodedUnknown.id, 42)
        @Expect(decodedUnknown.name, "Lin")
        @Expect(decodedUnknown.tags[2], "reflect")
        @Expect(decodedUnknown.address.zipcode, 518000)
        match (decodedUnknown.nick) {
            case Some(_) => @Expect(false)
            case None => @Expect(true)
        }

        let partiallyOrdered = YJson.fromJson("{" +
                "\"user_id\":42," +
                "\"scores\":{\"english\":88,\"math\":95}," +
                "\"name\":\"Lin\"," +
                "\"nick\":null," +
                "\"address\":{\"zipcode\":518000,\"street_name\":\"Nanshan Road\"}," +
                "\"age\":28," +
                "\"tags\":[\"cangjie\",\"json\",\"reflect\"]" +
            "}", codec: PersonJson)
        @Expect(partiallyOrdered.id, 42)
        @Expect(partiallyOrdered.name, "Lin")
        @Expect(partiallyOrdered.tags[2], "reflect")
        @Expect(partiallyOrdered.address.zipcode, 518000)

        let mixedOrder = YJson.fromJson("{" +
                "\"tags\":[\"cangjie\",\"json\",\"reflect\"]," +
                "\"age\":28," +
                "\"user_id\":42," +
                "\"address\":{\"zipcode\":518000,\"street_name\":\"Nanshan Road\"}," +
                "\"nick\":null," +
                "\"name\":\"Lin\"," +
                "\"scores\":{\"english\":88,\"math\":95}" +
            "}", codec: PersonJson)
        @Expect(mixedOrder.id, 42)
        @Expect(mixedOrder.name, "Lin")
        @Expect(mixedOrder.scores["math"], 95)
        @Expect(mixedOrder.address.street, "Nanshan Road")
    }

    @TestCase
    func generatedPersonFieldIdDispatchKeepsFallbackSemanticsForStringAndBytes(): Unit {
        let escapedAndUnicodeUnknown = "{" +
            "\"user_\\u0069d\":42," +
            "\"名字\":{\"nested\":[1,true,null]}," +
            "\"name\":\"Lin\"," +
            "\"age\":28," +
            "\"tags\":[\"cangjie\",\"json\"]," +
            "\"scores\":{\"math\":95}," +
            "\"address\":{\"zipcode\":518000,\"street_\\u006eame\":\"Nanshan Road\"}," +
            "\"nick\":null" +
            "}"

        let fromString = YJson.fromJson(escapedAndUnicodeUnknown, codec: PersonJson)
        let fromBytes = YJson.fromJson(yJsonGeneratedRegressionBytes(escapedAndUnicodeUnknown), codec: PersonJson)
        @Expect(fromString.id, 42)
        @Expect(fromString.address.street, "Nanshan Road")
        @Expect(fromBytes.id, fromString.id)
        @Expect(fromBytes.name, fromString.name)
        @Expect(fromBytes.address.street, fromString.address.street)
        @Expect(fromBytes.scores["math"], 95)
    }

    @TestCase
    func fastReaderSkipsUnknownEscapedStringsWithoutAllocatingValues(): Unit {
        let decoded = YJson.fromJson("{" +
                "\"user_id\":42," +
                "\"ignored\":{\"escaped\":\"a\\\"b\\\\c\\n\\t\\uD834\\uDD1E\",\"array\":[\"x\",{\"y\":\"z\"}]}," +
                "\"name\":\"Lin\"," +
                "\"age\":28," +
                "\"tags\":[\"cangjie\",\"json\"]," +
                "\"scores\":{\"math\":95}," +
                "\"address\":{\"street_name\":\"Nanshan Road\",\"zipcode\":518000}," +
                "\"nick\":null" +
            "}", codec: PersonJson)
        @Expect(decoded.id, 42)
        @Expect(decoded.address.zipcode, 518000)
    }

    @TestCase
    func jsonCodecConfigCanRejectUnknownDirectFields(): Unit {
        @Expect(yJsonGeneratedRegressionThrows({ =>
            let _ = YJson.fromJson("{\"profile_id\":1,\"alias\":\"one\",\"level\":7,\"extra\":true}", codec: ProfileRecordJson, options: JsonReadOptions(unknownFieldPolicy: JsonUnknownFieldPolicy.Reject))
        }))
    }

}
