/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_native

import std.collection.*
import oros.bytes.ByteView
import oros.io.{Reader, Writer}
import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*

private class NativeBackendTestOutput <: Writer {
    private let bytes = ArrayList<Byte>()
    public func write(value: ByteView): Int64 {
        if (value.size == 0) { return 0 }
        bytes.add(value[0])
        1
    }
    func toBytes(): Array<Byte> { bytes.toArray() }
    func toString(): String { String.fromUtf8(toBytes()) }
}

private class NativeViewNullNode <: JsonNode {
    public func kind(): JsonKind { JsonKind.Null }
    public func size(): Int64 { 0 }
    public func toString(): String { "null" }
    public func toPrettyString(indent: String): String { toString() }
}

private class NativeTargetFloat16Codec <: JsonCodec<Float16> {
    public func write(value: Float16, writer: JsonWriter): Unit { writer.writeFloat64(Float64(value)) }
    public func read(reader: JsonReader): Float16 { JsonCodecs.float16.read(reader) }
}

private class NativeTargetFloat32Codec <: JsonCodec<Float32> {
    public func write(value: Float32, writer: JsonWriter): Unit { writer.writeFloat64(Float64(value)) }
    public func read(reader: JsonReader): Float32 { JsonCodecs.float32.read(reader) }
}

private class NativeTargetFloatByteStream <: Reader {
    private let bytes: Array<Byte>
    private var offset: Int64 = 0
    public init(text: String) { bytes = unsafe { text.rawData().clone() } }
    public func read(buffer: Array<Byte>): Int64 {
        if (offset == bytes.size || buffer.isEmpty()) { return 0 }
        buffer[0] = bytes[offset]
        offset++
        1
    }
}

private class FilteredSpanCodec <: JsonCodec<Int64> {
    FilteredSpanCodec(let limit: Int64) {}

    public func read(reader: JsonReader): Int64 {
        let root = GeneratedSupportV1.captureValue(reader, 128)
        try {
            let filtered = root.openObjectReaderExcluding("kind")
            filtered.startObject()
            let _ = filtered.readName()
            let nested = GeneratedSupportV1.captureValue(filtered, limit)
            let value = try { nested.materialize()["x"].asInt64() } finally { nested.close() }
            filtered.endObject()
            GeneratedSupportV1.finishReader(filtered)
            value
        } finally { root.close() }
    }

    public func write(value: Int64, writer: JsonWriter): Unit {
        GeneratedSupportV1.writeValue(
            JsonObject().put("kind", JsonNode.string("cat")).put("v", JsonObject().put("x", JsonNode.int64(value))),
            writer)
    }
}

@Test
class NativeStreamBackendTest {
    @TestCase
    func negativeZeroSurvivesDocumentMaterializationAndClose(): Unit {
        let document = NativeBackends.customNative.parseDocument(
            "{\"zero\":-0,\"integer\":7,\"text\":\"x\",\"flag\":true,\"nil\":null,\"fraction\":-0.0}")
        let root = document.root()
        let zero = root.member("zero").getOrThrow()
        let copies = [zero.materialize(), document.materialize()["zero"],
            document.materialize(32)["zero"]]
        for (copy in copies) {
            @Expect(copy.asNumberText(), "-0")
            @Expect(copy.asInt64(), 0)
            @Expect(copy.asUInt64(), 0u64)
            @Expect(copy.asFloat64().toBits(), 0x8000000000000000u64)
        }
        @Expect(root.member("integer").getOrThrow().asInt64(), 7)
        for (name in ["text", "flag", "nil", "fraction"]) {
            @Expect(@AssertThrows[JsonException](root.member(name).getOrThrow().asInt64()).code,
                "type_mismatch")
        }
        document.close()
        @Expect(@AssertThrows[JsonException](zero.asInt64()).code, "resource_closed")
        @Expect(@AssertThrows[JsonException](zero.asUInt64()).code, "resource_closed")
        @Expect(@AssertThrows[JsonException](zero.asFloat64()).code, "resource_closed")
        @Expect(@AssertThrows[JsonException](zero.asNumberText()).code, "resource_closed")
        @Expect(@AssertThrows[JsonException](zero.kind()).code, "resource_closed")
        @Expect(@AssertThrows[JsonException](zero.materialize()).code, "resource_closed")
        @Expect(copies[0].asFloat64().toBits(), 0x8000000000000000u64)
    }

    @TestCase
    func float16And32ReadsPreserveNegativeZeroAndExactRounding(): Unit {
        let json = NativeBackends.customNative
        @Expect(json.fromJson("-0", codec: JsonCodecs.int64), 0)
        for (text in ["-0", "{\"zero\":-0}"]) {
            try (document = json.parseDocument(text)) {
                let zero = if (text == "-0") { document.root() }
                    else { document.root().member("zero").getOrThrow() }
                @Expect(zero.asNumberText(), "-0")
                @Expect(zero.asInt64(), 0)
                @Expect(zero.asUInt64(), 0u64)
                @Expect(zero.materialize().asUInt64(), 0u64)
                @Expect(zero.asFloat64().toBits(), 0x8000000000000000u64)
            }
        }
        for (options in [JsonReadOptions.defaults, JsonReadOptions(),
            JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.LastWins)]) {
            for ((text, bits) in [("1.0000000596046448", 0x3f800001u32),
                ("-1.0000000596046448", 0xbf800001u32),
                ("2048.0003662109375", 0x45000002u32),
                ("7.0064923216240854e-46", 1u32),
                ("340282356779733661637539395458142568447", 0x7f7fffffu32),
                ("340282356779733661637539395458142568448", 0x7f800000u32),
                ("-0", 0x80000000u32), ("-0.0", 0x80000000u32),
                ("-0e0", 0x80000000u32), ("-1e-1000", 0x80000000u32)]) {
                for (codec in [JsonCodecs.float32, NativeTargetFloat32Codec()]) {
                    @Expect(YJson.fromJson(text, codec: codec, options: options).toBits(), bits)
                    @Expect(json.fromJson(text, codec: codec, options: options).toBits(), bits)
                    @Expect(json.fromJson(unsafe { text.rawData().clone() }, codec: codec,
                        options: options).toBits(), bits)
                    @Expect(json.fromJson(NativeTargetFloatByteStream(text), codec: codec,
                        options: options).toBits(), bits)
                }
            }
            for ((text, bits) in [("1.0004882812500001", 0x3c01u16),
                ("-1.0004882812500001", 0xbc01u16),
                ("2.98023223876953126e-8", 1u16),
                ("65519.99999999999999999999", 0x7bffu16), ("65520", 0x7c00u16),
                ("-0", 0x8000u16), ("-0.0", 0x8000u16),
                ("-0e0", 0x8000u16), ("-1e-1000", 0x8000u16)]) {
                for (codec in [JsonCodecs.float16, NativeTargetFloat16Codec()]) {
                    @Expect(YJson.fromJson(text, codec: codec, options: options).toBits(), bits)
                    @Expect(json.fromJson(text, codec: codec, options: options).toBits(), bits)
                    @Expect(json.fromJson(unsafe { text.rawData().clone() }, codec: codec,
                        options: options).toBits(), bits)
                    @Expect(json.fromJson(NativeTargetFloatByteStream(text), codec: codec,
                        options: options).toBits(), bits)
                }
            }
        }
    }

    @TestCase
    func encodeIsByteIdenticalToPureForWriteConfigs(): Unit {
        let codec = JsonCodecs.stringMap(JsonCodecs.string)
        let value = HashMap<String, String>()
        value["<key>"] = "line\n仓颉"
        let json = NativeBackends.customNative
        for (config in [JsonWriteOptions.compact, JsonWriteOptions.pretty(),
            JsonWriteOptions(indent: "  ", htmlSafe: true)]) {
            let pure = NativeBackendTestOutput()
            let native = NativeBackendTestOutput()
            YJson.writeJson(value, pure, codec: codec, options: config)
            json.writeJson(value, native, codec: codec, options: config)
            @Expect(native.toString(), pure.toString())
        }
    }

    @TestCase
    func decodeUsesTypedCodecAndEnforcesInputLimit(): Unit {
        let codec = JsonCodecs.array(JsonCodecs.int64)
        let json = NativeBackends.customNative
        let value = json.fromJson(YJsonByteArrayInputStream("[1,2,3]"), codec: codec)
        @Expect(value.size, 3)
        @Expect(value[2], 3)
        let typeError = @AssertThrows[JsonException](json.fromJson(
            YJsonByteArrayInputStream("1.25"), codec: JsonCodecs.int64))
        @Expect(typeError.code, "parse_error")
        let error = @AssertThrows[JsonException](json.fromJson(
            YJsonByteArrayInputStream("[1,2,3]"), codec: codec,
            options: JsonReadOptions(maxInputBytes: 4)))
        @Expect(error.code, "document_too_large")
    }

    @TestCase
    func backendDepthCountsContainersRatherThanScalarChildren(): Unit {
        let backend = NativeBackends.customNative
        let document = backend.parseDocument("[7]", options: JsonReadOptions(maxDepth: 1))
        try { @Expect(document.root().element(0).getOrThrow().asInt64(), 7) }
        finally { document.close() }
        @Expect(@AssertThrows[JsonException](
            backend.parseDocument("[[]]", options: JsonReadOptions(maxDepth: 1))).code, "max_depth")
        let output = NativeBackendTestOutput()
        let limit = JsonWriteOptions(maxDepth: 1)
        @Expect(@AssertThrows[JsonException](
            backend.writeJson(JsonNode.parse("[[]]"), output, options: limit)).code, "max_depth")
        @Expect(output.toBytes().size, 0)
        backend.writeJson(JsonNode.parse("[7]"), output, options: limit)
        @Expect(output.toString(), "[7]")
    }

    @TestCase
    func nativeViewWriteRejectsOnlyAncestorCycles(): Unit {
        let backend = NativeBackends.customNative
        let output = NativeBackendTestOutput()
        let cycle = JsonArray()
        let next = JsonObject().put("next", cycle)
        cycle.add(next)
        @Expect(@AssertThrows[JsonException](backend.writeJson(cycle, output)).code, "cyclic_json_node")
        @Expect(output.toBytes().size, 0)
        let shared = JsonArray().add(JsonNode.int64(7))
        let repeated = JsonArray().add(shared).add(shared)
        backend.writeJson(repeated, output)
        @Expect(output.toString(), "[[7],[7]]")
    }

    @TestCase
    func nativeViewWriteKeepsCallerDefinedNodeImplementations(): Unit {
        let backend = NativeBackends.customNative
        let external = NativeViewNullNode()
        let output = NativeBackendTestOutput()
        backend.writeJson(JsonArray().add(external), output)
        @Expect(output.toString(), "[null]")
    }

    @TestCase
    func filteredReplayUsesTheNestedOriginalByteSpan(): Unit {
        let backend = NativeBackends.customNative
        let text = "{\"kind\":\"cat\",\"v\":{\"x\" : 7}}"
        @Expect(backend.fromJson(YJsonByteArrayInputStream(text), codec: FilteredSpanCodec(9)), 7)
        @Expect(@AssertThrows[JsonException](
            backend.fromJson(YJsonByteArrayInputStream(text), codec: FilteredSpanCodec(8))).code,
            "buffered_value_too_large")
    }

    @TestCase
    func filteredReplayUsesTheLastWinningSourceSpan(): Unit {
        let backend = NativeBackends.customNative
        let text = "{\"kind\":\"cat\",\"v\":{\"x\":11},\"\\u0076\":{\"x\" : 7}}"
        let options = JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.LastWins)
        @Expect(backend.fromJson(YJsonByteArrayInputStream(text), codec: FilteredSpanCodec(9), options: options), 7)
        @Expect(@AssertThrows[JsonException](backend.fromJson(YJsonByteArrayInputStream(text),
            codec: FilteredSpanCodec(8), options: options)).code, "buffered_value_too_large")
    }

    @TestCase
    func outputLimitFailsBeforeNativeWrites(): Unit {
        let output = NativeBackendTestOutput()
        let error = @AssertThrows[JsonException](NativeBackends.customNative.writeJson(
            "too long", output, codec: JsonCodecs.string,
            options: JsonWriteOptions(maxOutputBytes: 4)))
        @Expect(error.code, "output_too_large")
        @Expect(output.toBytes().size, 0)
    }
}
