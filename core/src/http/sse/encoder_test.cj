/*
 * Server-Sent Events encoder regression tests.
 *
 * Adapted from Wirestack `src/sse/encoder_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-content.md).
 *
 * Changed for Oros: the package is `oros.http.sse`. Round-tripping through the
 * migrated decoder is kept (`representableEventsRoundtripAcrossEveryCut`), and
 * the serialized bytes are additionally compared against independently written
 * wire vectors, so the encoder cannot pass by agreeing with its own decoder.
 * Multi-line data, an empty payload and explicit cursor resets are pinned.
 */

package oros.http.sse

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@Test
class SseEncoderTest {
    @TestCase
    func representableEventsRoundtripAcrossEveryCut(): Unit {
        for (event in [SseEvent(""), SseEvent("first\n\nlast\n", eventType: " update", lastEventId: " 42"),
            SseEvent("雪🙂\u{0000}", eventType: "custom", lastEventId: "cursor")]) {
            let encoder = SseEncoder()
            let bytes = encoder.encode(event, retryMilliseconds: Some(999999u64))
            for (cut in 0..=bytes.size) {
                let decoder = SseDecoder(lastEventId: "old")
                let first = decoder.decode(bytes, length: Some(cut))
                let decoded = if (first.event.isSome()) { first.event.getOrThrow() }
                    else { decoder.decode(bytes, offset: cut).event.getOrThrow() }
                @Expect(decoded.data, event.data)
                @Expect(decoded.eventType, event.eventType)
                @Expect(decoded.lastEventId, event.lastEventId)
                @Expect(decoder.lastEventId, event.lastEventId)
                @Expect(decoder.retryMilliseconds, Some(60000u64))
                decoder.close()
            }
        }
    }

    /* Independent wire vectors: exact bytes for the shapes a consumer sees. */
    @TestCase
    func exactWireVectorsForMultilineEmptyAndCursorReset(): Unit {
        let encoder = SseEncoder()
        @Expect(String.fromUtf8(encoder.encode(SseEvent("a"))),
            "event: message\nid: \ndata: a\n\n")
        @Expect(String.fromUtf8(encoder.encode(SseEvent("one\ntwo"))),
            "event: message\nid: \ndata: one\ndata: two\n\n")
        @Expect(String.fromUtf8(encoder.encode(SseEvent(""))),
            "event: message\nid: \ndata: \n\n")
        @Expect(String.fromUtf8(encoder.encode(SseEvent("x", eventType: "update", lastEventId: "9"),
            retryMilliseconds: Some(12u64))),
            "event: update\nid: 9\nretry: 12\ndata: x\n\n")
        /* Trailing and repeated LFs produce empty data lines, not dropped ones. */
        @Expect(String.fromUtf8(encoder.encode(SseEvent("a\n\n"))),
            "event: message\nid: \ndata: a\ndata: \ndata: \n\n")
        /* An empty cursor is written, so it clears rather than omits the cursor. */
        let reset = SseDecoder(lastEventId: "previous")
        let event = reset.decode(encoder.encode(SseEvent("y", lastEventId: ""))).event.getOrThrow()
        @Expect(event.lastEventId, "")
        @Expect(reset.lastEventId, "")
        reset.close()
        @Expect(String.fromUtf8(encoder.comment("keepalive")), ": keepalive\n\n")
        @Expect(String.fromUtf8(encoder.comment("a\nb")), ": a\n: b\n\n")
    }

    @TestCase
    func commentsDoNotDispatchAndPreserveFollowingEvent(): Unit {
        let encoder = SseEncoder()
        let decoder = SseDecoder(lastEventId: "retained")
        @Expect(decoder.decode(encoder.comment("keepalive\n雪\n")).event.isNone())
        @Expect(decoder.lastEventId, "retained")
        let event = decoder.decode(encoder.encode(SseEvent("next"))).event.getOrThrow()
        @Expect(event.data, "next")
        @Expect(event.lastEventId, "")
        decoder.close()
    }

    @TestCase
    func metadataAndCommentInjectionAreRejected(): Unit {
        let encoder = SseEncoder()
        for (value in ["x\ny", "x\ry", "x\u{0000}y"]) {
            @Expect(encoderFailure({ => encoder.encode(SseEvent("data", eventType: value)) }),
                SseErrorCode.InvalidMetadata)
            @Expect(encoderFailure({ => encoder.encode(SseEvent("data", lastEventId: value)) }),
                SseErrorCode.InvalidMetadata)
        }
        @Expect(encoderFailure({ => encoder.encode(SseEvent("x\ry")) }), SseErrorCode.InvalidMetadata)
        @Expect(encoderFailure({ => encoder.encode(SseEvent("x", eventType: "")) }),
            SseErrorCode.InvalidMetadata)
        @Expect(encoderFailure({ => encoder.comment("x\ry") }), SseErrorCode.InvalidMetadata)
        @Expect(encoderFailure({ => encoder.comment("x\u{0000}y") }), SseErrorCode.InvalidMetadata)
    }

    @TestCase
    func serializedBoundsIncludePrefixesAndDelimiters(): Unit {
        let event = SseEvent("a", eventType: "m", lastEventId: "i")
        let bytes = SseEncoder().encode(event)
        @Expect(bytes.size, 24)
        let exact = SseLimits(maximumLineBytes: 8, maximumEventBytes: 24, maximumFieldsPerEvent: 3,
            maximumBytesWithoutEvent: 24, maximumIdBytes: 1)
        @Expect(SseEncoder(limits: exact).encode(event).size, 24)
        @Expect(encoderFailure({ => SseEncoder(limits: SseLimits(maximumEventBytes: 23)).encode(event) }),
            SseErrorCode.EventLimit)
        @Expect(encoderFailure({ => SseEncoder(limits: SseLimits(maximumLineBytes: 7)).encode(event) }),
            SseErrorCode.LineLimit)
        @Expect(encoderFailure({ => SseEncoder(limits: SseLimits(maximumFieldsPerEvent: 2)).encode(event) }),
            SseErrorCode.FieldLimit)
        @Expect(encoderFailure({ =>
            SseEncoder(limits: SseLimits(maximumIdBytes: 1)).encode(SseEvent("", lastEventId: "雪"))
        }), SseErrorCode.IdLimit)
        @Expect(encoderFailure({ => SseEncoder(limits: SseLimits(maximumBytesWithoutEvent: 23)).encode(event) }),
            SseErrorCode.NoProgress)
        @Expect(encoderFailure({ => SseEncoder(limits: SseLimits(maximumLineBytes: 3)).comment("aa") }),
            SseErrorCode.LineLimit)
        @Expect(encoderFailure({ => SseEncoder(limits: SseLimits(maximumFieldsPerEvent: 1)).comment("a\nb") }),
            SseErrorCode.FieldLimit)
    }

    /* Retry is clamped to the encoder's own cap, never above it. */
    @TestCase
    func retryIsClampedAndZeroCapZeroesTheHint(): Unit {
        let encoder = SseEncoder(limits: SseLimits(maximumRetryMilliseconds: 5u64))
        @Expect(String.fromUtf8(encoder.encode(SseEvent("x"), retryMilliseconds: Some(999u64))),
            "event: message\nid: \nretry: 5\ndata: x\n\n")
        let capped = SseEncoder(limits: SseLimits(maximumRetryMilliseconds: 0u64))
        @Expect(String.fromUtf8(capped.encode(SseEvent("x"), retryMilliseconds: Some(77u64))),
            "event: message\nid: \nretry: 0\ndata: x\n\n")
    }
}

private func encoderFailure(operation: () -> Array<Byte>): SseErrorCode {
    try {
        operation()
        throw Exception("expected encoder rejection")
    } catch (error: SseException) {
        error.code
    }
}
