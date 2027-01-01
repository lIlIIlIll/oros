/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json

import std.unittest.*
import std.unittest.testmacro.*

private class HandwrittenCursorFailureCodec <: JsonCodec<Int64> {
    public func write(value: Int64, writer: JsonWriter): Unit {
        let _ = value
        writer.startObject()
        writer.writeName("items/~")
        writer.startArray()
        writer.writeNumberLiteral("01")
        writer.endArray()
        writer.endObject()
    }

    public func read(reader: JsonReader): Int64 {
        reader.startObject()
        let _ = reader.readName()
        reader.startArray()
        let value = reader.readInt64()
        reader.endArray()
        reader.endObject()
        value
    }
}

@Test
class JsonContextPathTest {
    @TestCase
    func semanticCursorsOwnPendingAndCompletedPaths(): Unit {
        let writer = JsonDirectWriter()
        writer.startObject()
        writer.writeName("items/~")
        @Expect(writer.path(), "/items~1~0")
        writer.startArray()
        @Expect(writer.path(), "/items~1~0")
        writer.writeInt64(1)
        @Expect(writer.path(), "/items~1~0")
        writer.endArray()
        @Expect(writer.path(), "")
        writer.endObject()
        @Expect(writer.finishString(), "{\"items/~\":[1]}")

        let reader = JsonDirectReader("{\"items/~\":[1]}")
        reader.startObject()
        @Expect(reader.readName(), "items/~")
        @Expect(reader.path(), "/items~1~0")
        reader.startArray()
        @Expect(reader.path(), "/items~1~0")
        @Expect(reader.readInt64(), 1)
        @Expect(reader.path(), "/items~1~0")
        reader.endArray()
        @Expect(reader.path(), "")
        reader.endObject()
        reader.expectEnd()
    }

    @TestCase
    func handwrittenCodecGetsAutomaticNestedFailurePaths(): Unit {
        let codec = HandwrittenCursorFailureCodec()
        let directWriteError = @AssertThrows[JsonException](Json.toJson(0, codec: codec))
        @Expect(directWriteError.code, "invalid_number")
        @Expect(directWriteError.path, "/items~1~0/0")

        let tapeWriter = BackendTapeWriterV1()
        let tapeWriteError = @AssertThrows[JsonException](codec.write(0, tapeWriter))
        @Expect(tapeWriteError.code, "invalid_number")
        @Expect(tapeWriteError.path, "/items~1~0/0")

        let directReadError = @AssertThrows[JsonException](
            Json.fromJson("{\"items/~\":[\"bad\"]}", codec: codec)
        )
        @Expect(directReadError.code, "parse_error")
        @Expect(directReadError.path, "/items~1~0/0")
        @Expect(directReadError.location.isSome())

        let validTape = BackendTapeWriterV1()
        validTape.startObject()
        validTape.writeName("items/~")
        validTape.startArray()
        validTape.writeString("bad")
        validTape.endArray()
        validTape.endObject()
        let tapeReadError = @AssertThrows[JsonException](
            codec.read(BackendTapeReaderV1(validTape.finishTape()))
        )
        @Expect(tapeReadError.code, "parse_error")
        @Expect(tapeReadError.path, "/items~1~0/0")
        @Expect(tapeReadError.location.isNone())
    }

    @TestCase
    func compactIntegerRunAdvancesTheNextFailurePath(): Unit {
        let writer = JsonDirectWriter()
        writer.startObject()
        writer.writeName("a/b")
        writer.startArray()
        writer.writeInt64(Int64.Min)
        writer.writeInt64(Int64.Max)
        writer.writeInt64(-9007199254740993)
        @Expect(writer.path(), "/a~1b")
        let invalid = @AssertThrows[JsonException](writer.writeNumberLiteral("01"))
        @Expect(invalid.path, "/a~1b/3")
        writer.writeNull()
        writer.writeInt64(7)
        writer.endArray()
        writer.endObject()
        @Expect(writer.finishString(), "{\"a/b\":[-9223372036854775808,9223372036854775807,-9007199254740993,null,7]}")
    }

    @TestCase
    func invalidTapeNumberLeavesTheNextArraySlotAvailable(): Unit {
        let writer = BackendTapeWriterV1()
        writer.startArray()
        writer.writeInt64(7)
        let invalid = @AssertThrows[JsonException](writer.writeNumberLiteral("01"))
        @Expect(invalid.code, "invalid_number")
        @Expect(invalid.path, "/1")
        writer.writeInt64(8)
        writer.endArray()
        let reader = BackendTapeReaderV1(writer.finishTape())
        reader.startArray()
        @Expect(reader.readInt64(), 7)
        @Expect(reader.readInt64(), 8)
        @Expect(!reader.hasArrayItem())
        reader.endArray()
        reader.expectEnd()
    }

    @TestCase
    func spanTapeCaptureKeepsOriginalByteLimitsAcrossReplay(): Unit {
        let tape: Array<Byte> = [
            b'Y', b'J', b'T', b'3', 2, 0, 0, 0,
            0, 0, 0, 0, 3, 0, 0, 0, // [7] is three source bytes
            1, 0, 0, 0, 1, 0, 0, 0, // 7 starts at source byte one
            5, 1, 0, 0, 0, 2, 7, 0, 0, 0, 0, 0, 0, 0
        ]
        let tooSmall = @AssertThrows[JsonException](BackendTapeReaderV1(tape).readReplayValue(2))
        @Expect(tooSmall.code, "buffered_value_too_large")
        let root = BackendTapeReaderV1(tape).readReplayValue(3)
        try {
            @Expect(root.materialize().element(0).getOrThrow().asInt64(), 7)
        } finally { root.close() }
        let reader = BackendTapeReaderV1(tape)
        reader.startArray()
        @Expect(!reader.tryReadNull())
        let item = reader.readReplayValue(1)
        try { @Expect(item.materialize().asInt64(), 7) } finally { item.close() }
        reader.endArray()
        reader.expectEnd()
    }

    @TestCase
    func legacyTapeReplayRetainsTheAdmittedContainerDepth(): Unit {
        let depth = 257
        let writer = BackendTapeWriterV1(config: JsonWriteOptions(maxDepth: depth))
        writer.startObject()
        writer.writeName("kind")
        writer.writeString("tag")
        writer.writeName("payload")
        for (_ in 1..depth) { writer.startArray() }
        writer.writeInt64(7)
        for (_ in 1..depth) { writer.endArray() }
        writer.endObject()
        let reader = BackendTapeReaderV1(writer.finishTape(), config: JsonReadOptions(maxDepth: depth))
        let captured = reader.readReplayValue(0)
        try {
            let filtered = captured.openObjectReaderExcluding("kind")
            filtered.startObject()
            @Expect(filtered.readName(), "payload")
            for (_ in 1..depth) { filtered.startArray() }
            @Expect(filtered.readInt64(), 7)
            for (_ in 1..depth) { filtered.endArray() }
            @Expect(!filtered.hasObjectField())
            filtered.endObject()
            GeneratedSupportV1.finishReader(filtered)
        } finally { captured.close() }
    }

    @TestCase
    func repeatedNestedContainersKeepIndependentPathsAndDepthLimits(): Unit {
        let text = StringBuilder()
        text.append("[")
        for (_ in 0..4096) { text.append("{\"items\":[{\"id\":7}]},") }
        text.append("{\"items\":[{\"id\":8}]}]")
        let input = text.toString()
        for (limit in [512, 733, 1024]) {
            let options = JsonReadOptions(maxDepth: limit)
            let document = JsonNode.parse(input, config: options)
            @Expect(document.toJson(options: JsonWriteOptions(maxDepth: limit)), input)
            let error = @AssertThrows[JsonException](
                JsonNode.parse("{\"a/b\":[{\"x\":1,\"x\":2}]}", config: options)
            )
            @Expect(error.code, "duplicate_key")
            @Expect(error.path, "/a~1b/0")
        }
        let shallow = @AssertThrows[JsonException](JsonNode.parse(input, config: JsonReadOptions(maxDepth: 3)))
        @Expect(shallow.code, "max_depth")
    }

    @TestCase
    func decodeContextKeepsEmptyPathSemanticsWithoutPushes(): Unit {
        let context = GeneratedReadStateV1(JsonReadOptions())
        @Expect(context.currentPath(), "")
        context.popPath()
        @Expect(context.currentPath(), "")
        context.pushField("value")
        context.popPath()
        @Expect(context.currentPath(), "")
    }

    @TestCase
    func decodeContextBuildsArrayPathOnlyWhenRequested(): Unit {
        let context = GeneratedReadStateV1(JsonReadOptions())
        context.pushField("items")
        context.pushIndex(12)
        context.pushField("name")
        @Expect(context.currentPath(), "/items/12/name")
        context.popPath()
        context.popPath()
        @Expect(context.currentPath(), "/items")
    }

    @TestCase
    func encodeContextDoesNotMistakeBracketFieldForIndex(): Unit {
        let context = GeneratedWriteStateV1(JsonWriteOptions.compact)
        context.pushField("[literal")
        @Expect(context.currentPath(), "/[literal")
        context.pushIndex(3)
        @Expect(context.currentPath(), "/[literal/3")
    }

    @TestCase
    func encodeContextUpdatesReusablePathFrames(): Unit {
        let context = GeneratedWriteStateV1(JsonWriteOptions.compact)
        @Expect(context.currentPath(), "")
        context.updateLastField("ignored")
        context.updateLastIndex(99)
        @Expect(context.currentPath(), "")

        context.pushField("groups")
        context.pushIndex(0)
        context.updateLastIndex(63)
        @Expect(context.currentPath(), "/groups/63")
        context.popPath()
        context.updateLastField("featured")
        @Expect(context.currentPath(), "/featured")
        context.popPath()
        @Expect(context.currentPath(), "")
    }
}
