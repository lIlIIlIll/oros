/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json

import oros.io.{BytesReader, MemoryStream}
import oros.bytes.ByteView
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private class RegressionNonFastIntCodec <: JsonCodec<Int64> {
    public func write(value: Int64, writer: JsonWriter): Unit {
        writer.writeInt64(value)
    }

    public func read(reader: JsonReader): Int64 {
        reader.readInt64()
    }
}

private class RegressionPathFailingIntCodec <: JsonCodec<Int64> {
    public func write(value: Int64, writer: JsonWriter): Unit {
        if (value == 2) {
            throw writer.error("intentional encode failure", "test_failure")
        }
        writer.writeInt64(value)
    }

    public func read(reader: JsonReader): Int64 {
        reader.readInt64()
    }
}

private class RegressionReentrantStreamCodec <: JsonCodec<Int64> {
    public func write(value: Int64, writer: JsonWriter): Unit {
        let nested = MemoryStream()
        Json.writeJson(value + 1, nested, codec: JsonCodecs.int64)
        @Expect(String.fromUtf8(nested.toArray()), (value + 1).toString())
        writer.writeInt64(value)
    }

    public func read(reader: JsonReader): Int64 {
        let nested = Json.fromJson(BytesReader(ByteView("41")), codec: JsonCodecs.int64)
        @Expect(nested, 41)
        reader.readInt64()
    }
}

private let RegressionReentrantStreamJson: JsonCodec<Int64> = RegressionReentrantStreamCodec()

func jsonRegressionCanParse(text: String): Bool {
    try {
        let _ = JsonNode.parse(text)
        return true
    } catch (_: Exception) {
        return false
    }
}

func jsonRegressionDirectNameId(candidate: String, text: String): Int64 {
    let reader = JsonDirectReader(text)
    reader.startObject()
    @Assert(reader.hasObjectField())
    let id = reader.readNameId([candidate])
    let _ = reader.readInt64()
    reader.endObject()
    reader.expectEnd()
    id
}

func jsonRegressionDirectNameIdBytes(candidate: String, text: String): Int64 {
    let bytes = unsafe { text.rawData().clone() }
    let reader = JsonDirectReader(bytes)
    reader.startObject()
    @Assert(reader.hasObjectField())
    let id = reader.readNameId([candidate])
    let _ = reader.readInt64()
    reader.endObject()
    reader.expectEnd()
    id
}

func jsonRegressionFastNameId(candidate: String, text: String): Int64 {
    let reader = JsonFastReader(text)
    reader.startRawObject()
    @Assert(reader.hasRawObjectField(true))
    let names = unsafe {
        [candidate.rawData()]
    }
    let id = reader.readRawNameIdBytes(true, names)
    let _ = reader.readRawInt64()
    reader.endRawObject()
    reader.expectEnd()
    id
}

func jsonRegressionThrowsJsonException(action: () -> Unit): Bool {
    try {
        action()
        return false
    } catch (_: JsonException) {
        return true
    }
}

func jsonRegressionBytes(text: String): Array<Byte> {
    unsafe {
        text.rawData()
    }
}

func isFastCodec<T>(codec: JsonCodec<T>): Bool {
    match (codec) {
        case _: GeneratedCodecV1<T> => true
        case _ => false
    }
}

@Test
class JsonRegressionTest {
    @TestCase
    func escapedStringSizeCoversNativePreflightCategories(): Unit {
        @Expect(jsonEscapedStringLiteralSize("plain", false), 7)
        @Expect(jsonEscapedStringLiteralSize("\"\\\b\f\n\r\t\u{001F}", false), 22)
        @Expect(jsonEscapedStringLiteralSize("<>&='", false), 7)
        @Expect(jsonEscapedStringLiteralSize("<>&='", true), 32)
        @Expect(jsonEscapedStringLiteralSize("仓颉", false), 8)
    }

    @TestCase
    func htmlSafeFieldWritersPreserveUnicodeSegments(): Unit {
        let options = JsonWriteOptions(htmlSafe: true)
        let generated = JsonDirectWriter(options)
        generated.writeRawBeginObject()
        var first = generated.writeRawObjectEntryKnownNameStringBuffer(
            true, "text", "<仓&tail")
        let byteName = unsafe { "bytes".rawData() }
        first = generated.writeRawObjectEntryKnownNameStringBuffer(
            first, byteName, "<颉&tail")
        generated.writeRawEndObject()
        @Expect(
            generated.finishString(),
            "{\"text\":\"\\u003c仓\\u0026tail\",\"bytes\":\"\\u003c颉\\u0026tail\"}"
        )

        let output = MemoryStream()
        let stream = JsonDirectWriter(output, config: options)
        stream.startObject()
        stream.writeName("payload")
        stream.writeString("<仓&tail")
        stream.endObject()
        stream.finish()
        @Expect(String.fromUtf8(output.toArray()), "{\"payload\":\"\\u003c仓\\u0026tail\"}")
    }

    @TestCase
    func typedFacadeFallsBackToSemanticCodec(): Unit {
        @Expect(Json.fromJson("41", codec: RegressionNonFastIntCodec()), 41)
    }

    @TestCase
    func compactNameProbeMissKeepsGeneralDispatcherCursor(): Unit {
        let reader = JsonFastReader("{\"first\":1,\"second\":2}")
        let names = unsafe { ["first".rawData(), "second".rawData()] }
        let missing = unsafe { "missing".rawData() }
        reader.startRawObject()
        @Expect(reader.tryReadRawCompactNameTokenBytes(true, names[0]))
        @Expect(reader.readRawInt64(), 1)
        @Expect(!reader.tryReadRawCompactNameTokenBytes(false, missing))
        @Expect(reader.readRawNameIdBytes(false, names), 1)
        @Expect(reader.readRawInt64(), 2)
        reader.endRawObject()
        reader.expectEnd()
    }

    @TestCase
    func parserRejectsLeadingZeroesInNumbers(): Unit {
        @Expect(!jsonRegressionCanParse("{\"a\":01}"))
        @Expect(!jsonRegressionCanParse("{\"a\":-01}"))
        @Expect(jsonRegressionCanParse("{\"a\":0}"))
        @Expect(jsonRegressionCanParse("{\"a\":0.1}"))
        @Expect(jsonRegressionCanParse("{\"a\":0e1}"))
    }

    @TestCase
    func parserRejectsUnescapedControlChars(): Unit {
        @Expect(!jsonRegressionCanParse("{\"a\":\"\u{0001}\"}"))
        @Expect(jsonRegressionCanParse("{\"a\":\"\\u0001\"}"))
    }

    @TestCase
    func parserDecodesSurrogatePairs(): Unit {
        let value = JsonNode.parse("{\"a\":\"\\uD834\\uDD1E\"}").asObject().get("a").getOrThrow().asString()
        @Expect(value, "\u{1D11E}")
        @Expect(!jsonRegressionCanParse("{\"a\":\"\\uD834\"}"))
        @Expect(!jsonRegressionCanParse("{\"a\":\"\\uDD1E\"}"))
    }

    @TestCase
    func directReadersMatchNonAsciiFieldNames(): Unit {
        @Expect(jsonRegressionDirectNameId("名字", "{\"名字\":1}"), 0)
        @Expect(jsonRegressionFastNameId("名字", "{\"名字\":1}"), 0)
    }

    @TestCase
    func directNameIdValidatesEscapedSurrogates(): Unit {
        for (text in ["{\"\\uD800\":1}", "{\"\\uDC00\":1}"]) {
            let stringError = @AssertThrows[JsonException](
                jsonRegressionDirectNameId("plain", text))
            @Expect(stringError.code, "parse_error")
            let bytesError = @AssertThrows[JsonException](
                jsonRegressionDirectNameIdBytes("plain", text))
            @Expect(bytesError.code, "parse_error")
        }
        @Expect(jsonRegressionDirectNameId("plain", "{\"\\uD834\\uDD1E\":1}"), -1)
        @Expect(jsonRegressionDirectNameIdBytes("plain", "{\"\\uD834\\uDD1E\":1}"), -1)
    }

    @TestCase
    func fastReaderMatchesEscapedFieldNames(): Unit {
        @Expect(jsonRegressionFastNameId("a\"b", "{\"a\\\"b\":1}"), 0)
        @Expect(jsonRegressionFastNameId("plain", "{\"a\\\"b\":1}"), -1)
    }

    @TestCase
    func typedIntegerArrayPreservesTokenBoundaries(): Unit {
        let codec = JsonCodecs.array(JsonCodecs.int64)
        let text = " [ -0,\t-9223372036854775808 , 9223372036854775807\n] "
        @Expect(Json.fromJson(text, codec: codec), [0, Int64.Min, Int64.Max])
        for (invalid in ["[01]", "[-01]", "[1,]", "[1 2]", "[1", "[1.0]", "[1e2]"]) {
            let cursor = GeneratedSupportV1.readCursor(JsonFastReader(invalid))
            @AssertThrows[JsonException](cursor.readRawInt64Array())
        }
        for (wide in ["[9223372036854775808]", "[-9223372036854775809]"]) {
            let failure = @AssertThrows[JsonException](Json.fromJson(wide, codec: codec))
            @Expect(failure.code, "number_out_of_range")
            @Expect(failure.location.getOrThrow().byteOffset, wide.size - 1)
        }
        let syntax = @AssertThrows[JsonException](Json.fromJson("[1.0,]", codec: codec))
        @Expect(syntax.code, "parse_error")
    }

    @TestCase
    func compactIntegerArrayGrowsAfterShortPrefix(): Unit {
        let writer = DirectBufferWriterTarget(capacity: 1)
        let values = Array<Int64>(511, repeat: -99)
        let codec = JsonCodecs.array(JsonCodecs.int64)
        let small = Json.toJson(values, codec: codec)
        @Expect(small.size, 4 * values.size + 1)
        @Expect(Json.fromJson(small, codec: codec), values)
        let thresholds: Array<Int64> = [-100, -99, -10, -9, 0, 9, 10, 99, 100, 999, 1000]
        @Expect(Json.toJson(thresholds, codec: codec), "[-100,-99,-10,-9,0,9,10,99,100,999,1000]")
        let nested = JsonCodecs.array(codec)
        let arrays = Json.fromJson("[[], [1, -2], [3]]", codec: nested)
        @Expect(Json.toJson(arrays, codec: nested), "[[],[1,-2],[3]]")
        let reader = JsonFastReader("[[4],[]]")
        let outer = ArrayJsonCodec(codec)
        let viaCursor = outer.readFastWithCursor(reader, GeneratedSupportV1.readCursor(reader))
        reader.expectEnd()
        @Expect(viaCursor[0][0], 4)
        @Expect(viaCursor[1].size, 0)
        let lists = JsonCodecs.arrayList(codec)
        @Expect(Json.toJson(Json.fromJson("[[4],[]]", codec: lists), codec: lists), "[[4],[]]")
        values[values.size - 2] = Int64.Min
        values[values.size - 1] = Int64.Max
        writer.writeText("[0,")
        writer.writeCompactInt64Array(values)
        writer.writeByte(b']')
        let encoded = Json.toJson(values, codec: codec)
        @Expect(writer.buildString(), "[0,${encoded}]")
        @Expect(Json.fromJson(encoded, codec: codec), values)
        let limit = JsonWriteOptions(maxOutputBytes: encoded.size - 1)
        let error = @AssertThrows[JsonException](Json.toJson(values, codec: codec, options: limit))
        @Expect(error.code, "output_too_large")
    }

    @TestCase
    func streamCallsSupportSameThreadReentry(): Unit {
        @Expect(Json.fromJson(BytesReader(ByteView("7")), codec: RegressionReentrantStreamJson), 7)
        let output = MemoryStream()
        Json.writeJson(9, output, codec: RegressionReentrantStreamJson)
        @Expect(String.fromUtf8(output.toArray()), "9")
    }

    @TestCase
    func streamWriterCallsIsolateFailureAndConfigState(): Unit {
        let limited = JsonWriteOptions(maxOutputBytes: 3)
        @AssertThrows[JsonException](Json.writeJson("long", MemoryStream(), codec: JsonCodecs.string, options: limited))

        let compact = MemoryStream()
        Json.writeJson("safe", compact, codec: JsonCodecs.string)
        @Expect(String.fromUtf8(compact.toArray()), "\"safe\"")

        let pretty = MemoryStream()
        Json.writeJson([1, 2], pretty, codec: JsonCodecs.array(JsonCodecs.int64), options: JsonWriteOptions.pretty())
        @Expect(String.fromUtf8(pretty.toArray()).contains("\n"))

        let compactAgain = MemoryStream()
        Json.writeJson([1, 2], compactAgain, codec: JsonCodecs.array(JsonCodecs.int64))
        @Expect(String.fromUtf8(compactAgain.toArray()), "[1,2]")
    }

    @TestCase
    func writeByteLimitAppliesToAllPureTargets(): Unit {
        @AssertThrows[IllegalArgumentException](JsonWriteOptions(maxOutputBytes: -1))
        let config = JsonWriteOptions(maxOutputBytes: 3)
        let stringError = @AssertThrows[JsonException](Json.toJson("long", codec: JsonCodecs.string, options: config))
        @Expect(stringError.code, "output_too_large")
        let bytesError = @AssertThrows[JsonException](Json.toJsonBytes("long", codec: JsonCodecs.string, options: config))
        @Expect(bytesError.code, "output_too_large")
        let streamError = @AssertThrows[JsonException](Json.writeJson("long", MemoryStream(), codec: JsonCodecs.string, options: config))
        @Expect(streamError.code, "output_too_large")
    }

    @TestCase
    func streamWriterRejectsIllegalStructuralOrder(): Unit {
        let writer = JsonDirectWriter(MemoryStream(), config: JsonWriteOptions.compact)
        @AssertThrows[JsonException](writer.writeName("orphan"))
        writer.startArray()
        writer.writeNull()
        writer.endArray()
        writer.finish()
    }

    @TestCase
    func genericCollectionEncodeFrameReusePreservesFailurePaths(): Unit {
        let itemCodec = RegressionPathFailingIntCodec()
        let values = ArrayList<Int64>()
        values.add(1)
        values.add(2)
        let arrayError = @AssertThrows[JsonException](
            Json.toJson(values, codec: JsonCodecs.arrayList(itemCodec))
        )
        @Expect(arrayError.code, "test_failure")
        @Expect(arrayError.path, "/1")

        let entries = HashMap<String, Int64>()
        entries["ok"] = 1
        entries["broken"] = 2
        let mapError = @AssertThrows[JsonException](
            Json.toJson(entries, codec: JsonCodecs.stringMap(itemCodec))
        )
        @Expect(mapError.code, "test_failure")
        @Expect(mapError.path, "/broken")
    }

    @TestCase
    func specializedScalarCollectionCodecsPreservePublicSemantics(): Unit {
        let integers = ArrayList<Int64>()
        integers.add(-1)
        integers.add(0)
        integers.add(Int64.Max)
        let intCodec = JsonCodecs.arrayList(JsonCodecs.int64)
        @Expect(Json.fromJson("[ ]", codec: intCodec).isEmpty())
        @Expect(Json.fromJson(jsonRegressionBytes("[ ]"), codec: intCodec).isEmpty())
        let decodedIntegers = Json.fromJson(Json.toJson(integers, codec: intCodec), codec: intCodec)
        @Expect(decodedIntegers.size, 3)
        @Expect(decodedIntegers[0], -1)
        @Expect(decodedIntegers[2], Int64.Max)

        let strings = ArrayList<String>()
        strings.add("ASCII")
        strings.add("仓颉")
        strings.add("quote\"slash\\line\n")
        let stringCodec = JsonCodecs.arrayList(JsonCodecs.string)
        let emptyStrings = Json.fromJson("[ ]", codec: stringCodec)
        let emptyStringsAgain = Json.fromJson(jsonRegressionBytes("[]"), codec: stringCodec)
        emptyStrings.add("fresh")
        @Expect(emptyStringsAgain.isEmpty())
        let decodedStrings = Json.fromJson(Json.toJson(strings, codec: stringCodec), codec: stringCodec)
        @Expect(decodedStrings.size, 3)
        @Expect(decodedStrings[1], "仓颉")
        @Expect(decodedStrings[2], "quote\"slash\\line\n")

        let values = HashMap<String, Int64>()
        values["short"] = -7
        values["escaped\"key"] = Int64.Max
        let mapCodec = JsonCodecs.stringMap(JsonCodecs.int64)
        let emptyMap = Json.fromJson("{ }", codec: mapCodec)
        let emptyMapAgain = Json.fromJson(jsonRegressionBytes("{}"), codec: mapCodec)
        emptyMap["fresh"] = 1
        @Expect(emptyMapAgain.isEmpty())
        let decodedValues = Json.fromJson(Json.toJson(values, codec: mapCodec), codec: mapCodec)
        @Expect(decodedValues["short"], -7)
        @Expect(decodedValues["escaped\"key"], Int64.Max)

        let optionCodec = JsonCodecs.option(JsonCodecs.string)
        @Expect(Json.fromJson("null", codec: optionCodec).isNone())
        @Expect(Json.fromJson("\"仓颉\"", codec: optionCodec).getOrThrow(), "仓颉")
        @Expect(jsonRegressionThrowsJsonException({ =>
            let _ = Json.fromJson("[1,\"not-an-integer\"]", codec: intCodec)
        }))
    }

    @TestCase
    func compactInt64MapEncodeMatchesAcrossTargetsAndGrowth(): Unit {
        let codec = JsonCodecs.stringMap(JsonCodecs.int64)
        let empty = HashMap<String, Int64>()
        @Expect(Json.toJson(empty, codec: codec), "{}")
        @Expect(String.fromUtf8(Json.toJsonBytes(empty, codec: codec)), "{}")
        let emptyOutput = MemoryStream()
        Json.writeJson(empty, emptyOutput, codec: codec)
        @Expect(String.fromUtf8(emptyOutput.toArray()), "{}")

        let values = HashMap<String, Int64>(272)
        for (index in 0..256) {
            values["metric_${index}"] = index * 17 + 3
        }
        values[""] = 0
        values["negative"] = -7
        values["minimum"] = -9223372036854775808
        values["maximum"] = Int64.Max
        values["escaped\"key"] = 41
        values["slash\\key"] = 42
        values["line\nkey"] = 43
        values["仓颉😀"] = 44
        let longKeyBuilder = StringBuilder()
        for (_ in 0..5000) {
            longKeyBuilder.append("x")
        }
        let longKey = longKeyBuilder.toString()
        values[longKey] = 45

        let text = Json.toJson(values, codec: codec)
        let bytesText = String.fromUtf8(Json.toJsonBytes(values, codec: codec))
        let output = MemoryStream()
        Json.writeJson(values, output, codec: codec)
        let streamText = String.fromUtf8(output.toArray())
        @Expect(bytesText, text)
        @Expect(streamText, text)
        @Expect(Json.toJson(values, codec: JsonCodecs.stringMap(JsonCodecs.int64)), text)
        @Expect(Json.toJson(values), text)

        let decoded = Json.fromJson(text, codec: codec)
        let providerDecoded = Json.fromJson<HashMap<String, Int64>>(text)
        @Expect(decoded.size, values.size)
        @Expect(providerDecoded.size, values.size)
        @Expect(providerDecoded["maximum"], Int64.Max)
        @Expect(decoded["minimum"], -9223372036854775808)
        @Expect(decoded["maximum"], Int64.Max)
        @Expect(decoded["escaped\"key"], 41)
        @Expect(decoded["slash\\key"], 42)
        @Expect(decoded["line\nkey"], 43)
        @Expect(decoded["仓颉😀"], 44)
        @Expect(decoded[longKey], 45)

        let htmlValues = HashMap<String, Int64>()
        htmlValues["<tag>"] = 1
        let htmlText = Json.toJson(htmlValues, codec: codec, options: JsonWriteOptions(htmlSafe: true))
        @Expect(htmlText.contains("\\u003ctag\\u003e"))
        @Expect(Json.fromJson(htmlText, codec: codec)["<tag>"], 1)
        let prettyText = Json.toJson(htmlValues, codec: codec, options: JsonWriteOptions.pretty())
        @Expect(prettyText.contains("\n  \"<tag>\": 1\n"))
    }

    @TestCase
    func byteNativeAstMatchesStringAstAndRejectsInvalidUtf8(): Unit {
        let text = "{\"ascii\":\"value\",\"cjk\":\"仓颉\",\"emoji\":\"😀\",\"escaped\":\"line\\n\\u4ed3\",\"number\":-9223372036854775808}"
        let fromText = JsonNode.parse(text)
        let fromBytes = JsonNode.parse(unsafe { text.rawData() })
        @Expect(fromBytes.toString(), fromText.toString())
        @Expect(fromBytes.asObject().get("cjk").getOrThrow().asString(), "仓颉")
        let invalid: Array<Byte> = [b'{', b'"', b'x', b'"', b':', b'"', 0xC3u8, 0x28u8, b'"', b'}']
        let error = @AssertThrows[JsonException](JsonNode.parse(invalid))
        @Expect(error.code, "parse_error")
        @Expect(error.location.getOrThrow().byteOffset >= 6)
        let duplicate = unsafe { "{\"a\":1,\"a\":2}".rawData() }
        @Expect(JsonNode.parse(duplicate,
            config: JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.LastWins))
            .asObject().get("a").getOrThrow().asInt64(), 2)
        let duplicateError = @AssertThrows[JsonException](JsonNode.parse(
            duplicate,
            config: JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.Reject)
        ))
        let stringDuplicateError = @AssertThrows[JsonException](JsonNode.parse(
            "{\"a\":1,\"a\":2}",
            config: JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.Reject)
        ))
        @Expect(duplicateError.code, stringDuplicateError.code)
        @AssertThrows[JsonException](JsonNode.parse(unsafe { "{\"a\":\"unterminated".rawData() }))
        @AssertThrows[JsonException](JsonNode.parse(unsafe { "\"\\x\"".rawData() }))
    }

    @TestCase
    func fastReaderBytesEscapedAsciiDecodeKeepsValidationFallbacks(): Unit {
        let escapedAscii = JsonFastReader(jsonRegressionBytes("\"a\\\"b\\\\c\\n\\t\\uD834\\uDD1E\""))
        @Expect(escapedAscii.readRawString(), "a\"b\\c\n\t\u{1D11E}")
        escapedAscii.expectEnd()

        let rawUtf8 = JsonFastReader(jsonRegressionBytes("\"é\\n\""))
        @Expect(rawUtf8.readRawString(), "é\n")
        rawUtf8.expectEnd()

        let mixedRawUtf8 = jsonRegressionBytes("\"Cangjie JSON \\\"escape\\\" \\\\ slash / line\\n tab\\t raw 仓颉 Δ ✓ unicode \\u4ed3\\u9889 \\u0394 \\u2713\"")
        @Expect(
            Json.fromJson(mixedRawUtf8, codec: JsonCodecs.string),
            "Cangjie JSON \"escape\" \\ slash / line\n tab\t raw 仓颉 Δ ✓ unicode 仓颉 Δ ✓"
        )
        @Expect(jsonRegressionThrowsJsonException({ =>
            let invalidUtf8: Array<Byte> = [b'"', 0xE4u8, 0xB8u8, b'\\', b'n', b'"']
            let _ = Json.fromJson(invalidUtf8, codec: JsonCodecs.string)
        }))
    }

    @TestCase
    func nativeStringDecodeFallsBackForRawUtf8WhenValidatingBytes(): Unit {
        let text = "\"仓颉\\n\""
        let bytes = jsonRegressionBytes(text)
        match (jsonNativeDecodeString(bytes, bytes.size, 0, true)) {
            case Some(_) => throw JsonException("native scanner should leave raw UTF-8 validation to fallback")
            case None => ()
        }
        @Expect(Json.fromJson(text, codec: JsonCodecs.string), "仓颉\n")
    }

    @TestCase
    func fastReaderDecodesEscapedStringChunks(): Unit {
        @Expect(
            Json.fromJson("\"left\\\"mid\\\\line\\n\\t\\u4ed3\\u9889\\uD834\\uDD1Eright\"", codec: JsonCodecs.string),
            "left\"mid\\line\n\t仓颉\u{1D11E}right"
        )
    }

    @TestCase
    func fastReaderEscapedStringPreservesByteValidationFallback(): Unit {
        let text = "\"仓颉\\n\\u2713\""
        @Expect(Json.fromJson(jsonRegressionBytes(text), codec: JsonCodecs.string), "仓颉\n✓")
        @Expect(jsonRegressionThrowsJsonException({ =>
            let _ = Json.fromJson(jsonRegressionBytes("\"\\uD834\""), codec: JsonCodecs.string)
        }))
    }

    @TestCase
    func floatWritersRejectNonFiniteValues(): Unit {
        @Expect(jsonRegressionThrowsJsonException({ =>
            let _ = Json.toJson(Float64.NaN, codec: JsonCodecs.float64)
        }))
        @Expect(jsonRegressionThrowsJsonException({ =>
            let _ = Json.toJson(Float64.Inf, codec: JsonCodecs.float64)
        }))
    }

    @TestCase
    func jsonExceptionCarriesStructuredParseLocation(): Unit {
        try {
            let _ = JsonNode.parse("{\n\"a\":01}")
            throw JsonException("expected parse failure")
        } catch (error: JsonException) {
            @Expect(error.code, "parse_error")
            @Expect(error.location.getOrThrow().byteOffset, 7)
            @Expect(error.location.getOrThrow().line, 2)
            @Expect(error.location.getOrThrow().column, 6)
            @Expect(error.path, "")
        }
    }

    @TestCase
    func jsonReadOptionsAlwaysReportErrorLocation(): Unit {
        try {
            let _ = JsonNode.parse(
                "{\n\"a\":01}",
                config: JsonReadOptions()
            )
            throw JsonException("expected parse failure")
        } catch (error: JsonException) {
            @Expect(error.location.getOrThrow().byteOffset, 7)
            @Expect(error.location.getOrThrow().line, 2)
            @Expect(error.location.getOrThrow().column, 6)
        }
    }

    @TestCase
    func jsonReadConfigCanRejectDuplicateKeys(): Unit {
        @Expect(jsonRegressionThrowsJsonException({ =>
            let _ = JsonNode.parse(
                "{\"a\":1,\"a\":2}",
                config: JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.Reject)
            )
        }))
    }

    @TestCase
    func exactIntegersUseInt64AndFractionalSyntaxPreservesLiteral(): Unit {
        let value = JsonNode.parse("42", config: JsonReadOptions())
        @Expect(value.asInt64(), 42)
        @Expect(JsonNode.parse("42.0").asNumberText(), "42.0")
    }

    @TestCase
    func jsonConfigDefaultsKeepExistingCompactBehavior(): Unit {
        @Expect(jsonReadOptionsUsesDefaultFastPath(JsonReadOptions.defaults))
        @Expect(JsonWriteOptions.compact.newline, "")
        @Expect(JsonWriteOptions.compact.indent, "")
        @Expect(!JsonWriteOptions.compact.useSpaceAfterSeparators)
        @Expect(!JsonWriteOptions.compact.htmlSafe)
        @Expect(Json.toJson("<tag>", codec: JsonCodecs.string), "\"<tag>\"")
        @Expect(Json.toJson("<tag>", codec: JsonCodecs.string, options: JsonWriteOptions(htmlSafe: true)), "\"\\u003ctag\\u003e\"")
    }
}
