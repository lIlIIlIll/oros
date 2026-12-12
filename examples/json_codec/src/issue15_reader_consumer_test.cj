/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_codec_consumer

import oros.io.BytesReader
import oros.bytes.ByteView
import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*
import oros_json_macros.*

// Issue #15 R07/R15 external-consumer regressions: generated codecs must use
// the reader paths for skipped unknown members and boolean fields.

private func issue15ReaderBytes(text: String): Array<Byte> {
    unsafe { text.rawData().clone() }
}

private func issue15ReaderErrorCode(action: () -> Unit): String {
    try {
        action()
        ""
    } catch (error: JsonException) {
        error.code
    }
}

@JsonCodec
class Issue15ReaderKnown {
    public var value: Int64 = 0

    public init() {}
}

@JsonCodec
class Issue15ReaderFlag {
    public var flag: Bool = false

    public init() {}
}

@Test
class Issue15ReaderGeneratedConsumerTest {
    @TestCase
    func generatedCodecsSkipSpacedUnknownObjects(): Unit {
        let text = "{\"value\":7,\"extra\":{\"a\":1, \"b\":2, \"c\":[1, 2, {\"d\":3}]}}"
        // Default options use the generated fast path.
        @Expect(Json.fromJson<Issue15ReaderKnown>(text).value, 7)
        @Expect(Json.fromJson<Issue15ReaderKnown>(issue15ReaderBytes(text)).value, 7)
        // Non-default options use the semantic/direct path.
        let semantic = JsonReadOptions(maxDepth: 257)
        @Expect(Json.fromJson<Issue15ReaderKnown>(text, options: semantic).value, 7)
        @Expect(Json.fromJson<Issue15ReaderKnown>(issue15ReaderBytes(text),
            options: semantic).value, 7)
        @Expect(Json.fromJson<Issue15ReaderKnown>(BytesReader(ByteView(text))).value, 7)
    }

    @TestCase
    func generatedCodecsStillRejectMalformedSkippedObjects(): Unit {
        let malformed = "{\"value\":7,\"extra\":{\"a\":1, \"b\":2,}}"
        let fast = { => let _ = Json.fromJson<Issue15ReaderKnown>(malformed) }
        @Expect(issue15ReaderErrorCode(fast), "parse_error")
        let semantic = JsonReadOptions(maxDepth: 257)
        let direct = { => let _ = Json.fromJson<Issue15ReaderKnown>(malformed,
            options: semantic) }
        @Expect(issue15ReaderErrorCode(direct), "parse_error")
    }

    @TestCase
    func generatedBoolFieldTruncationReturnsParseError(): Unit {
        let truncated = "{\"flag\":"
        let codecAction: () -> Unit = { =>
            let _ = Json.fromJson(truncated, codec: Issue15ReaderFlagJson)
        }
        @Expect(issue15ReaderErrorCode(codecAction), "parse_error")
        let textAction: () -> Unit = { =>
            let _ = Json.fromJson<Issue15ReaderFlag>(truncated)
        }
        @Expect(issue15ReaderErrorCode(textAction), "parse_error")
        let semantic = JsonReadOptions(maxDepth: 257)
        let semanticAction: () -> Unit = { =>
            let _ = Json.fromJson<Issue15ReaderFlag>(truncated, options: semantic)
        }
        @Expect(issue15ReaderErrorCode(semanticAction), "parse_error")
        let bytesAction: () -> Unit = { =>
            let _ = Json.fromJson<Issue15ReaderFlag>(issue15ReaderBytes(truncated))
        }
        @Expect(issue15ReaderErrorCode(bytesAction), "parse_error")
        let streamAction: () -> Unit = { =>
            let _ = Json.fromJson<Issue15ReaderFlag>(BytesReader(ByteView(truncated)))
        }
        @Expect(issue15ReaderErrorCode(streamAction), "parse_error")
    }

    @TestCase
    func generatedBoolFieldCompleteLiteralsStillDecode(): Unit {
        @Expect(Json.fromJson<Issue15ReaderFlag>("{\"flag\":true}").flag, true)
        @Expect(Json.fromJson<Issue15ReaderFlag>("{\"flag\":false}").flag, false)
        let encodedTrue = Json.fromJson("{\"flag\":true}", codec: Issue15ReaderFlagJson)
        @Expect(encodedTrue.flag, true)
        let encodedFalse = Json.fromJson("{\"flag\":false}", codec: Issue15ReaderFlagJson)
        @Expect(encodedFalse.flag, false)
        let roundTrip = Json.fromJson(Json.toJson(encodedTrue, codec: Issue15ReaderFlagJson),
            codec: Issue15ReaderFlagJson)
        @Expect(roundTrip.flag, true)
    }
}
