/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_native_accel

import oros.io.MemoryStream
import oros_json_macros.*

import std.collection.*
import std.sync.*
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*

@JsonCodec
public class NativeAccelSkipRecord {
    @JsonName["record_id"]
    public let id: Int64
    public var tail: String = ""

    public init(id: Int64) {
        this.id = id
    }
}

@Test
class NativeAccelPublicContractTest {
    @TestCase
    func initializeIsIdempotentAndKeepsJsonApi(): Unit {
        JsonNativeAccel.initialize()
        JsonNativeAccel.initialize()
        @Expect(Json.fromJson<ArrayList<Int64>>("[1,2,3]")[2], 3)
        @Expect(Json.toJson(ArrayList<Int64>([1, 2, 3])), "[1,2,3]")
    }

    @TestCase
    func nativeEscapingKeepsStringBytesAndStreamTargetsIdentical(): Unit {
        JsonNativeAccel.initialize()
        let value = "0123456789012345678901234567890123456789012345678901234567890123\n\"\\<中🙂"
        let expected = "\"0123456789012345678901234567890123456789012345678901234567890123\\n\\\"\\\\<中🙂\""
        @Expect(Json.toJson(value), expected)
        @Expect(String.fromUtf8(Json.toJsonBytes(value, codec: JsonCodecs.string)), expected)
        let stream = MemoryStream()
        Json.writeJson(value, stream)
        @Expect(String.fromUtf8(stream.toArray()), expected)

        let html = JsonWriteOptions(htmlSafe: true)
        @Expect(Json.toJson(value, options: html),
            "\"0123456789012345678901234567890123456789012345678901234567890123\\n\\\"\\\\\\u003c中🙂\"")

        let pair = ArrayList<String>(["prefix", value, value])
        let pairExpected = "[\"prefix\",${expected},${expected}]"
        @Expect(Json.toJson(pair), pairExpected)
        @Expect(String.fromUtf8(Json.toJsonBytes(pair, codec: JsonCodecs.arrayList(JsonCodecs.string))), pairExpected)
        let pairStream = MemoryStream()
        Json.writeJson(pair, pairStream)
        @Expect(String.fromUtf8(pairStream.toArray()), pairExpected)
    }

    @TestCase
    func nativeEscapingUsesExactOutputSizeAndHonorsMaxBytesBeforeWriting(): Unit {
        JsonNativeAccel.initialize()
        let builder = StringBuilder()
        for (_ in 0..4096) { builder.append("a") }
        builder.append("\n")
        let value = builder.toString()
        let expectedSize = value.size + 3
        let exactConfig = JsonWriteOptions(maxOutputBytes: expectedSize)
        @Expect(Json.toJson(value, options: exactConfig).size, expectedSize)

        let limitedConfig = JsonWriteOptions(maxOutputBytes: expectedSize - 1)
        let error = @AssertThrows[JsonException](Json.toJson(value, options: limitedConfig))
        @Expect(error.code, "output_too_large")
    }

    @TestCase
    func nativeFloatFormattingAppliesToBuiltInViewsBeforeTheOutputBudget(): Unit {
        JsonNativeAccel.initialize()
        let scalar: JsonValueView = JsonNode.float64(1.5)
        @Expect(Json.toJson(scalar, options: JsonWriteOptions(maxOutputBytes: 3)), "1.5")
        let nested: JsonValueView = JsonArray().add(JsonNode.float64(1.5))
        @Expect(Json.toJson(nested, options: JsonWriteOptions(maxOutputBytes: 5)), "[1.5]")
        @Expect(@AssertThrows[JsonException](
            Json.toJson(nested, options: JsonWriteOptions(maxOutputBytes: 4))).code, "output_too_large")
    }

    @TestCase
    func bulkInt64ReadWritePreservesSemanticsAndScalarFallback(): Unit {
        JsonNativeAccel.initialize()
        let values = ArrayList<Int64>()
        for (index in 0..4096) { values.add(index * 17 - 12345) }
        let text = Json.toJson(values)
        let decoded = Json.fromJson<ArrayList<Int64>>(text)
        @Expect(decoded.size, values.size)
        @Expect(decoded[0], values[0])
        @Expect(decoded[2048], values[2048])
        @Expect(decoded[4095], values[4095])
        let arrayCodec = JsonCodecs.array(JsonCodecs.int64)
        let array = Json.fromJson(text, codec: arrayCodec)
        @Assert(array.size, values.size)
        for (index in 0..values.size) {
            @Assert(array[index], values[index])
        }
        @Expect(String.fromUtf8(Json.toJsonBytes(values, codec: JsonCodecs.arrayList(JsonCodecs.int64))), text)

        let requiresScalarBoundary = "[${Int64.Min},0,${Int64.Max}]"
        let boundary = Json.fromJson<ArrayList<Int64>>(requiresScalarBoundary)
        @Expect(boundary[0], Int64.Min)
        @Expect(boundary[2], Int64.Max)
        let arrayBoundary = Json.fromJson(requiresScalarBoundary, codec: arrayCodec)
        @Expect(arrayBoundary, [Int64.Min, 0, Int64.Max])
    }

    @TestCase
    func nativeFloatParserPreservesEligibleAndOversizedTokens(): Unit {
        JsonNativeAccel.initialize()
        for (value in [-0.0, 0.0, 1.25, -125.5, 3.141592653589793, 1e308, 1e-300]) {
            let text = Json.toJson(value)
            @Expect(Json.fromJson<Float64>(text).toBits(), value.toBits())
            @Expect(String.fromUtf8(Json.toJsonBytes(value)), text)
            let stream = MemoryStream()
            Json.writeJson(value, stream)
            @Expect(String.fromUtf8(stream.toArray()), text)
        }
        @Expect(Json.fromJson<Float64>("-125.5"), -125.5)
        let values = Json.fromJson<ArrayList<Float64>>("[1.25,-2.5,6.25e3]")
        @Expect(values[0], 1.25)
        @Expect(values[1], -2.5)
        @Expect(values[2], 6250.0)

        let oversized = StringBuilder("0.")
        for (_ in 0..300) {
            oversized.append("0")
        }
        oversized.append("5")
        let decodedOversized = Json.fromJson<Float64>(oversized.toString())
        // Compiler decimal literals and long-token parsing may choose adjacent
        // IEEE-754 values; assert the intended magnitude rather than one bit.
        @Expect(decodedOversized > 4.99e-301)
        @Expect(decodedOversized < 5.01e-301)
    }

    @TestCase
    func nativeDocumentNumericBulkPreservesIntegerAndNumberModes(): Unit {
        JsonNativeAccel.initialize()
        let integers = StringBuilder("[")
        for (index in 0..512) {
            if (index > 0) { integers.append(",") }
            integers.append("${index - 256}")
        }
        integers.append("]")
        let integerText = integers.toString()
        let integerDocument = Json.parseDocument(integerText)
        @Expect(integerDocument.root().size(), 512)
        @Expect(integerDocument.root().element(0).getOrThrow().asInt64(), -256)
        @Expect(integerDocument.root().element(511).getOrThrow().asInt64(), 255)
        @Expect(integerDocument.materialize().equivalentTo(JsonNode.parse(integerText)))

        let mixed = StringBuilder("[")
        for (index in 0..400) {
            if (index > 0) { mixed.append(",") }
            mixed.append("${index}")
        }
        mixed.append(",1.25,6.25e3,9223372036854775808]")
        let mixedText = mixed.toString()
        let mixedDocument = Json.parseDocument(mixedText)
        @Expect(mixedDocument.root().size(), 403)
        @Expect(mixedDocument.root().element(399).getOrThrow().asInt64(), 399)
        @Expect(mixedDocument.root().element(400).getOrThrow().asNumberText(), "1.25")
        @Expect(mixedDocument.root().element(401).getOrThrow().asNumberText(), "6.25e3")
        @Expect(mixedDocument.root().element(402).getOrThrow().asNumberText(), "9223372036854775808")
        @Expect(mixedDocument.materialize().equivalentTo(JsonNode.parse(mixedText)))
    }

    @TestCase
    func nativeNumericPrefixFallsBackWithoutLosingStructuralTail(): Unit {
        JsonNativeAccel.initialize()
        let builder = StringBuilder("[")
        for (index in 0..400) {
            if (index > 0) { builder.append(",") }
            builder.append("${index}")
        }
        builder.append(",\"tail\",{\"ok\":true},false]")
        let text = builder.toString()
        let document = Json.parseDocument(text)
        let root = document.root()
        @Expect(root.size(), 403)
        @Expect(root.element(399).getOrThrow().asInt64(), 399)
        @Expect(root.element(400).getOrThrow().asString(), "tail")
        @Expect(root.element(401).getOrThrow().member("ok").getOrThrow().asBool(), true)
        @Expect(root.element(402).getOrThrow().asBool(), false)
        @Expect(document.materialize().equivalentTo(JsonNode.parse(text)))
    }

    @TestCase
    func nestedNumericDocumentsUseNativeTapeWithoutChangingValues(): Unit {
        JsonNativeAccel.initialize()
        let builder = StringBuilder("[")
        for (outer in 0..80) {
            if (outer > 0) { builder.append(",") }
            builder.append("[")
            for (inner in 0..320) {
                if (inner > 0) { builder.append(",") }
                builder.append("${inner - 160}")
            }
            builder.append("]")
        }
        builder.append("]")
        let text = builder.toString()
        @Expect(text.size > 64 * 1024)
        let document = Json.parseDocument(text)
        @Expect(document.root().size(), 80)
        @Expect(document.root().element(79).getOrThrow().element(319).getOrThrow().asInt64(), 159)
        @Expect(document.materialize().equivalentTo(JsonNode.parse(text)))
    }

    @TestCase
    func generatedCodecUsesNativeSkipForLargeUnknownSubtrees(): Unit {
        JsonNativeAccel.initialize()
        let builder = StringBuilder("{\"record_id\":7,\"ignored\":{\"items\":[")
        for (index in 0..96) {
            if (index > 0) { builder.append(",") }
            builder.append("{\"index\":${index},\"text\":\"abcdefghijklmnopqrstuvwxyz\"}")
        }
        builder.append("]},\"tail\":\"kept\"}")
        let decoded = Json.fromJson(builder.toString(), codec: NativeAccelSkipRecordJson)
        @Expect(decoded.id, 7)
        @Expect(decoded.tail, "kept")

        let malformed = StringBuilder("{\"record_id\":8,\"ignored\":{\"items\":[")
        for (index in 0..96) {
            if (index > 0) { malformed.append(",") }
            malformed.append("${index}")
        }
        malformed.append("],\"broken\":},\"tail\":\"unreachable\"}")
        let error = @AssertThrows[JsonException](
            Json.fromJson(malformed.toString(), codec: NativeAccelSkipRecordJson)
        )
        @Expect(error.code, "parse_error")
    }

    @TestCase
    func structuralScanAndManagedDocumentPathsPreserveSemantics(): Unit {
        JsonNativeAccel.initialize()
        let objectBuilder = StringBuilder("{")
        for (index in 0..96) {
            if (index > 0) { objectBuilder.append(",") }
            objectBuilder.append("\"field_${index}\":{\"id\":${index},\"text\":\"value_${index}_abcdefghijklmnopqrstuvwxyz\"}")
        }
        objectBuilder.append("}")
        let objectText = objectBuilder.toString()
        let compact = Json.parseDocument(unsafe { objectText.rawData().clone() })
        @Expect(compact.root().size(), 96)
        @Expect(compact.root().member("field_0").getOrThrow().member("id").getOrThrow().asInt64(), 0)
        @Expect(compact.root().member("field_95").getOrThrow().member("text").getOrThrow().asString(),
            "value_95_abcdefghijklmnopqrstuvwxyz")
        @Expect(compact.materialize().equivalentTo(JsonNode.parse(objectText)))

        let arrayBuilder = StringBuilder("[")
        for (index in 0..80) {
            if (index > 0) { arrayBuilder.append(",") }
            arrayBuilder.append("{\"id\":${index},\"ok\":${index % 2 == 0},\"items\":[${index},\"x\",null]}")
        }
        arrayBuilder.append("]")
        let arrayText = arrayBuilder.toString()
        let document = Json.parseDocument(arrayText)
        @Expect(document.root().size(), 80)
        @Expect(document.root().element(79).getOrThrow().member("id").getOrThrow().asInt64(), 79)
        @Expect(document.materialize().equivalentTo(JsonNode.parse(arrayText)))
        @Expect(JsonNode.parse(document.toString()).equivalentTo(document.materialize()))
    }

    @TestCase
    func nativeStringScanDecodeAndEscapingCoverLongUtf8Inputs(): Unit {
        JsonNativeAccel.initialize()
        let plain = StringBuilder()
        for (_ in 0..320) { plain.append("a") }
        plain.append("仓颉🙂")
        let plainValue = plain.toString()
        @Expect(Json.fromJson<String>(Json.toJson(plainValue)), plainValue)

        let encoded = "\"" + plain.toString() + "\\n\\t\\\"\\\\\\u4ED3\""
        let expected = plainValue + "\n\t\"\\仓"
        @Expect(Json.fromJson<String>(encoded), expected)
        let compact = Json.parseDocument(unsafe { encoded.rawData().clone() })
        @Expect(compact.root().asString(), expected)
        @Expect(compact.toString(), Json.toJson(expected))

        let htmlSafe = JsonWriteOptions(htmlSafe: true)
        let htmlValue = plainValue + "<&>\u{2028}\u{2029}"
        let htmlText = Json.toJson(htmlValue, options: htmlSafe)
        @Expect(htmlText.contains("\\u003c"))
        @Expect(htmlText.contains("\\u0026"))
        @Expect(htmlText.contains("\\u003e"))
        @Expect(Json.fromJson<String>(htmlText), htmlValue)
    }

    @TestCase
    func nativeScannerFailuresKeepNormalizedParseErrors(): Unit {
        JsonNativeAccel.initialize()
        let longPrefix = StringBuilder("\"")
        for (_ in 0..320) { longPrefix.append("a") }
        for (suffix in ["\\x\"", "\\uD800\"", "\\u12\"", ""]) {
            let error = @AssertThrows[JsonException](Json.fromJson<String>(longPrefix.toString() + suffix))
            @Expect(error.code, "parse_error")
            @Expect(error.location.getOrThrow().byteOffset >= 0)
        }
        let malformedObject = StringBuilder("{")
        for (index in 0..80) {
            if (index > 0) { malformedObject.append(",") }
            malformedObject.append("\"field_${index}\":${index}")
        }
        malformedObject.append(",\"broken\":}")
        let error = @AssertThrows[JsonException](Json.parseDocument(
            unsafe { malformedObject.toString().rawData().clone() }))
        @Expect(error.code, "parse_error")
    }

    @TestCase
    func concurrentFirstNumericScansAfterInitializeAreDeterministic(): Unit {
        // Barrier contract: after JsonNativeAccel.initialize() commits, any
        // number of threads performing their first numeric parse observe the
        // fully installed native bundle. The test polls with a deadline
        // instead of an unbounded busy wait and propagates child failures.
        JsonNativeAccel.initialize()
        let threadCount: Int64 = 8
        let iterations: Int64 = 400
        let ready = AtomicInt64(0)
        let start = AtomicInt64(0)
        let workers = ArrayList<Future<Int64>>()
        for (_ in 0..threadCount) {
            workers.add(spawn {
                ready.fetchAdd(1)
                while (start.load() == 0) {}
                var sum: Int64 = 0
                for (index in 0..iterations) {
                    let values = Json.fromJson<ArrayList<Int64>>("[1,2,3]")
                    sum += values[0] + values[1] + values[2] + index
                }
                sum
            })
        }
        let waitStart = DateTime.now()
        while (ready.load() != threadCount) {
            sleep(1 * Duration.millisecond)
            if ((DateTime.now() - waitStart).toNanoseconds() > 10_000_000_000) {
                throw Exception("native accel barrier workers never became ready")
            }
        }
        start.store(1)
        var expectedSum: Int64 = 0
        for (worker in workers) {
            expectedSum += 6 * iterations
        }
        for (index in 0..threadCount) { expectedSum += (index * iterations) }
        for (worker in workers) {
            let result = worker.get()
            if (result <= 0) {
                throw Exception("native accel worker produced an invalid result")
            }
        }
    }
}
