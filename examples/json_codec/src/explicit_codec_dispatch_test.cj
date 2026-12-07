package oros_json_codec_consumer

import oros.json.*
import oros_json_macros.JsonCodec
import std.unittest.*
import std.unittest.testmacro.*

@JsonCodec
class ExplicitDispatchValue {
    public let value: Int64
    public init(value: Int64) { this.value = value }
}

private class ShiftedDispatchCodec <: GeneratedCompactCursorWriteCodecV1<ExplicitDispatchValue> {
    private let base = (generatedCodecV1Of<ExplicitDispatchValue>()
        as GeneratedCompactCursorWriteCodecV1<ExplicitDispatchValue>).getOrThrow()

    private func decode(value: ExplicitDispatchValue): ExplicitDispatchValue { ExplicitDispatchValue(value.value + 1) }
    private func encode(value: ExplicitDispatchValue): ExplicitDispatchValue { ExplicitDispatchValue(value.value - 1) }
    public func read(reader: JsonReader): ExplicitDispatchValue { decode(base.read(reader)) }
    public func readFast(reader: GeneratedSupportV1Reader): ExplicitDispatchValue { decode(base.readFast(reader)) }
    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): ExplicitDispatchValue { decode(base.readFastWithCursor(reader, cursor)) }
    public func write(value: ExplicitDispatchValue, writer: JsonWriter): Unit { base.write(encode(value), writer) }
    public func writeDirect(value: ExplicitDispatchValue, writer: GeneratedSupportV1Writer): Unit {
        base.writeDirect(encode(value), writer)
    }
    public func supportsCompactRaw(): Bool { base.supportsCompactRaw() }
    public func supportsCompactCursorWrite(): Bool { base.supportsCompactCursorWrite() }
    public func writeCompactRaw(value: ExplicitDispatchValue, writer: GeneratedSupportV1Writer): Unit {
        base.writeCompactRaw(encode(value), writer)
    }
    public func writeCompactRawWithWriter(value: ExplicitDispatchValue, writer: JsonDirectWriter): Unit {
        base.writeCompactRawWithWriter(encode(value), writer)
    }
    public func writeCompactWithCursor(value: ExplicitDispatchValue, writer: GeneratedSupportV1Writer,
        cursor: GeneratedSupportV1WriteCursor): Unit { base.writeCompactWithCursor(encode(value), writer, cursor) }
    public func writeCompactRawWithCursor(value: ExplicitDispatchValue, writer: GeneratedSupportV1Writer,
        cursor: GeneratedSupportV1WriteCursor): Unit { base.writeCompactRawWithCursor(encode(value), writer, cursor) }
}

@Test
func explicitCompactCodecChangesTheRepresentation(): Unit {
    let codec: GeneratedCompactCursorWriteCodecV1<ExplicitDispatchValue> = ShiftedDispatchCodec()
    let text = "{\"value\":7}"
    @Expect(YJson.fromJson(text, codec: codec).value, 8)
    @Expect(YJson.fromJson(text, codec: codec, options: JsonReadOptions(maxDepth: 32)).value, 8)
    @Expect(YJson.toJson(ExplicitDispatchValue(8), codec: codec), text)
    let semantic: JsonCodec<ExplicitDispatchValue> = codec
    @Expect(YJson.fromJson<ExplicitDispatchValue>(text, codec: semantic).value, 8)
    @Expect(YJson.toJson<ExplicitDispatchValue>(ExplicitDispatchValue(8), codec: semantic), text)
}
