/*
 * Server-Sent Events decoder regression tests.
 *
 * Adapted from Wirestack `src/sse/decoder_test.cj` and
 * `src/sse/deterministic_fuzz_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-content.md).
 *
 * Changed for Oros: the package is `oros.http.sse`; every upstream assertion is
 * kept, and the byte-level cases additionally compare split decoding against a
 * single-window decode of the same input (events, cursor, retry and the
 * remaining suffix). No network, no session and no clock are involved.
 */

package oros.http.sse

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@Test
class SseDecoderTest {
    @TestCase
    func bomAndLineEndingsHaveIndependentExpectedEvents(): Unit {
        let decoder = SseDecoder()
        let bytes = "\u{feff}data: €😀\r\nid: first\r\n\r\ndata: second\r\rdata: third\n\n".toArray()
        let first = decoder.decode(bytes)
        @Expect(first.event.getOrThrow().data, "€😀")
        @Expect(first.event.getOrThrow().lastEventId, "first")
        let second = decoder.decode(bytes, offset: first.consumed)
        @Expect(second.event.getOrThrow().data, "second")
        let third = decoder.decode(bytes, offset: first.consumed + second.consumed)
        @Expect(third.event.getOrThrow().data, "third")
        decoder.close()
        let doubled = SseDecoder()
        @Expect(doubled.decode("\u{feff}\u{feff}data: ignored\n\n".toArray()).event.isNone())
        @Expect(doubled.decode("data: kept\n\n".toArray()).event.getOrThrow().data, "kept")
        doubled.close()
    }

    @TestCase
    func incompleteUtf8PrefixReplacesOnceAtLineEndAndEofNeverDispatches(): Unit {
        for (prefix in [[226u8], [226u8, 130u8], [240u8, 144u8, 128u8]]) {
            let decoder = SseDecoder()
            let _ = decoder.decode("data:".toArray())
            let _ = decoder.decode(prefix)
            @Expect(decoder.decode([10u8, 10u8]).event.getOrThrow().data, "\u{fffd}")
            decoder.close()
        }
        let incomplete = SseDecoder()
        @Expect(incomplete.decode("data: x\n".toArray()).event.isNone())
        incomplete.finish()
        @Expect(incomplete.lastEventId, "")
        incomplete.close()
        @Expect(incomplete.retainedBytes, 0u64)
    }

    @TestCase
    func multilineEmptyDataAndOpaquePayload(): Unit {
        let decoder = SseDecoder()
        let input = "data: first\ndata:  second\nevent: custom\nid: cursor\n\ndata:\n\ndata: [DONE]\n\n".toArray()
        let first = decoder.decode(input)
        let event = first.event.getOrThrow()
        @Expect(event.data, "first\n second")
        @Expect(event.eventType, "custom")
        @Expect(event.lastEventId, "cursor")
        @Expect(first.consumed < input.size)
        let second = decoder.decode(input, offset: first.consumed)
        @Expect(second.event.getOrThrow().data, "")
        @Expect(second.event.getOrThrow().eventType, "message")
        @Expect(second.event.getOrThrow().lastEventId, "cursor")
        let third = decoder.decode(input, offset: first.consumed + second.consumed)
        @Expect(third.event.getOrThrow().data, "[DONE]")
        decoder.close()
    }

    @TestCase
    func blankLineCommitsIdOnlyBlockAndEofDropsPendingId(): Unit {
        let decoder = SseDecoder(lastEventId: "old")
        let _ = decoder.decode("id: next\n".toArray())
        @Expect(decoder.lastEventId, "old")
        @Expect(decoder.decode("\n".toArray()).event.isNone())
        @Expect(decoder.lastEventId, "next")
        let _ = decoder.decode("id: unfinished\ndata: pending\n".toArray())
        @Expect(decoder.lastEventId, "next")
        decoder.finish()
        @Expect(decoder.lastEventId, "next")
        @Expect(@AssertThrows[SseException](decoder.decode(Array<Byte>())).code == SseErrorCode.Closed)
        decoder.close()
    }

    @TestCase
    func emptyIdOnlyBlockClearsWithoutDispatchAtBlankLine(): Unit {
        let decoder = SseDecoder(lastEventId: "old")
        @Expect(decoder.decode("id:\n".toArray()).event.isNone())
        @Expect(decoder.lastEventId, "old")
        @Expect(decoder.decode("\n".toArray()).event.isNone())
        @Expect(decoder.lastEventId, "")
        decoder.finish()
        @Expect(decoder.lastEventId, "")
        decoder.close()
    }

    @TestCase
    func lastValidIdWinsAtBlankLineAcrossByteCuts(): Unit {
        for (ending in ["\n", "\r", "\r\n"]) {
            let decoder = SseDecoder(lastEventId: "seed")
            let lines = "id: first${ending}id: last${ending}id: invalid\u{0000}${ending}"
            for (byte in lines.toArray()) {
                @Expect(decoder.decode([byte]).event.isNone())
                @Expect(decoder.lastEventId, "seed")
            }
            for (byte in ending.toArray()) {
                @Expect(decoder.decode([byte]).event.isNone())
                @Expect(decoder.lastEventId, "last")
            }
            @Expect(decoder.decode("id:\n".toArray()).event.isNone())
            decoder.finish()
            @Expect(decoder.lastEventId, "last")
            decoder.close()
        }
    }

    @TestCase
    func onlyDispatchedEventsResetProgressAcrossResponses(): Unit {
        for (block in ["id: x\n", "id: x\n\n"]) {
            let decoder = SseDecoder(limits: SseLimits(maximumBytesWithoutEvent: block.size * 2))
            for (_ in 0..2) {
                @Expect(decoder.decode(block.toArray()).event.isNone())
                decoder.resetResponse()
            }
            @Expect(@AssertThrows[SseException](decoder.decode([10u8])).code == SseErrorCode.NoProgress)
        }
        let empty = "data:\n\n".toArray()
        let decoder = SseDecoder(limits: SseLimits(maximumBytesWithoutEvent: empty.size))
        for (_ in 0..2) {
            @Expect(decoder.decode(empty).event.getOrThrow().data, "")
        }
        decoder.close()
    }

    @TestCase
    func retryIsImmediateDigitOnlyClampedWithoutOverflow(): Unit {
        let decoder = SseDecoder(limits: SseLimits(maximumRetryMilliseconds: 123u64))
        let _ = decoder.decode("retry: 42\n".toArray())
        @Expect(decoder.retryMilliseconds.getOrThrow(), 42u64)
        for (value in ["", "-1", "+2", " 3", "4 ", "١", "999999999999999999999x"]) {
            let _ = decoder.decode(("retry: " + value + "\n").toArray())
            @Expect(decoder.retryMilliseconds.getOrThrow(), 42u64)
        }
        let _ = decoder.decode("retry: 999999999999999999999999999999999999999999\n".toArray())
        @Expect(decoder.retryMilliseconds.getOrThrow(), 123u64)
        let _ = decoder.decode("retry: 00000\n".toArray())
        @Expect(decoder.retryMilliseconds.getOrThrow(), 0u64)
        decoder.close()
    }

    @TestCase
    func zeroRetryCapIgnoresHintsAcrossEveryChunkBoundary(): Unit {
        for (value in ["0", "00000", "42", "999999999999999999999999999999999999999999"]) {
            let bytes = ("retry: " + value + "\r\n").toArray()
            for (cut in 0..=bytes.size) {
                let decoder = SseDecoder(limits: SseLimits(maximumRetryMilliseconds: 0u64))
                let _ = decoder.decode(bytes, length: Some(cut))
                @Expect(decoder.retryMilliseconds.isNone())
                let _ = decoder.decode(bytes, offset: cut)
                @Expect(decoder.retryMilliseconds.isNone())
                decoder.close()
            }
        }
        let zero = "retry:0\r\n".toArray()
        for (cut in 0..=zero.size) {
            let decoder = SseDecoder(limits: SseLimits(maximumRetryMilliseconds: 1u64))
            let _ = decoder.decode("retry:1\n".toArray())
            let _ = decoder.decode(zero, length: Some(cut))
            let _ = decoder.decode(zero, offset: cut)
            @Expect(decoder.retryMilliseconds, Some(0u64))
            decoder.close()
        }
    }

    @TestCase
    func nullIdIsIgnoredAndEmptyIdClearsCursor(): Unit {
        let decoder = SseDecoder(lastEventId: "previous")
        let first = decoder.decode("id: bad\u{0000}value\ndata: x\n\n".toArray()).event.getOrThrow()
        @Expect(first.lastEventId, "previous")
        let second = decoder.decode("id\ndata: y\n\n".toArray()).event.getOrThrow()
        @Expect(second.lastEventId, "")
        @Expect(decoder.lastEventId, "")
        decoder.close()
    }

    @TestCase
    func blankBlocksResetEventTypeAndFieldsNotNoProgress(): Unit {
        let decoder = SseDecoder(limits: SseLimits(maximumFieldsPerEvent: 2))
        let _ = decoder.decode("event: discarded\n\n: comment\nunknown: ignored\n\n".toArray())
        let event = decoder.decode("Event: case-sensitive\ndata: kept\n\n".toArray()).event.getOrThrow()
        @Expect(event.eventType, "message")
        @Expect(event.data, "kept")
        decoder.close()
    }

    @TestCase
    func malformedUtf8UsesEncodingStandardReplacement(): Unit {
        let prefix = "data: ".toArray()
        let malformed = [194u8, 65u8, 224u8, 128u8, 128u8, 237u8, 160u8, 128u8,
            240u8, 144u8, 128u8, 244u8, 144u8, 128u8, 128u8, 255u8]
        let bytes = Array<Byte>(prefix.size + malformed.size + 2, repeat: 10u8)
        prefix.copyTo(bytes)
        malformed.copyTo(bytes, 0, prefix.size, malformed.size)
        let decoder = SseDecoder()
        let event = decoder.decode(bytes).event.getOrThrow()
        @Expect(event.data, "\u{fffd}A\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}")
        decoder.close()
    }

    @TestCase
    func lineBoundChecksBeforeGrowthAndFailureReleasesStorage(): Unit {
        let limits = SseLimits(maximumLineBytes: 7)
        let decoder = SseDecoder(limits: limits)
        @Expect(decoder.decode("data: x\n\n".toArray()).event.getOrThrow().data, "x")
        let error = @AssertThrows[SseException](decoder.decode("data: xx".toArray()))
        @Expect(error.code == SseErrorCode.LineLimit)
        @Expect(decoder.retainedBytes, 0u64)
        @Expect(@AssertThrows[SseException](decoder.decode(Array<Byte>())).code == SseErrorCode.Closed)
    }

    @TestCase
    func eventByteBoundIncludesIgnoredFieldsAndBlankDelimiter(): Unit {
        let decoder = SseDecoder(limits: SseLimits(maximumEventBytes: 8))
        @Expect(decoder.decode("data:x\n\n".toArray()).event.getOrThrow().data, "x")
        let error = @AssertThrows[SseException](decoder.decode("x:1234567".toArray()))
        @Expect(error.code == SseErrorCode.EventLimit)
        @Expect(decoder.retainedBytes, 0u64)
    }

    @TestCase
    func fieldsIncludeCommentsAndUnknownNames(): Unit {
        let decoder = SseDecoder(limits: SseLimits(maximumFieldsPerEvent: 2))
        let error = @AssertThrows[SseException](decoder.decode(":a\nunknown\n:b\n".toArray()))
        @Expect(error.code == SseErrorCode.FieldLimit)
        @Expect(decoder.retainedBytes, 0u64)
    }

    @TestCase
    func noProgressIsNotResetByHeartbeatOrCursorOnlyBlocks(): Unit {
        let decoder = SseDecoder(limits: SseLimits(maximumBytesWithoutEvent: 8))
        let _ = decoder.decode(":\n\nid\n\n\n".toArray())
        let error = @AssertThrows[SseException](decoder.decode("\n".toArray()))
        @Expect(error.code == SseErrorCode.NoProgress)
        @Expect(decoder.retainedBytes, 0u64)
        let progressing = SseDecoder(limits: SseLimits(maximumBytesWithoutEvent: 8))
        for (_ in 0..10) {
            @Expect(progressing.decode("data:x\n\n".toArray()).event.getOrThrow().data, "x")
        }
        progressing.close()
    }

    @TestCase
    func decodedIdBoundIncludesReplacementExpansion(): Unit {
        let decoder = SseDecoder(limits: SseLimits(maximumIdBytes: 3))
        let first = decoder.decode([105u8, 100u8, 58u8, 255u8, 10u8, 10u8])
        @Expect(first.event.isNone())
        @Expect(decoder.lastEventId, "\u{fffd}")
        let error = @AssertThrows[SseException](decoder.decode([105u8, 100u8, 58u8, 255u8, 255u8, 10u8]))
        @Expect(error.code == SseErrorCode.IdLimit)
        @Expect(decoder.retainedBytes, 0u64)
    }

    @TestCase
    func windowsLifecycleAndHardCeilings(): Unit {
        let decoder = SseDecoder()
        @Expect(decoder.decode(Array<Byte>()).consumed, 0)
        @AssertThrows[IllegalArgumentException](decoder.decode([0u8], offset: -1))
        @AssertThrows[IllegalArgumentException](decoder.decode([0u8], length: Int64.Max))
        @Expect(decoder.decode("xxdata:x\n\nyy".toArray(), offset: 2, length: 8).event.getOrThrow().data, "x")
        @Expect(decoder.retainedBytes <= SseLimits().maximumRetainedBytes)
        decoder.close()
        decoder.close()
        decoder.finish()
        @Expect(decoder.retainedBytes, 0u64)
        @AssertThrows[IllegalArgumentException](SseLimits(maximumLineBytes: 0))
        @AssertThrows[IllegalArgumentException](SseLimits(maximumEventBytes: 16 * 1024 * 1024 + 1))
        @AssertThrows[IllegalArgumentException](SseLimits(maximumFieldsPerEvent: 65537))
        @AssertThrows[IllegalArgumentException](SseLimits(maximumBytesWithoutEvent: 64 * 1024 * 1024 + 1))
        @AssertThrows[IllegalArgumentException](SseLimits(maximumIdBytes: 65537))
        @AssertThrows[IllegalArgumentException](SseLimits(maximumRetryMilliseconds: 86400001u64))
        @Expect(@AssertThrows[SseException](SseDecoder(lastEventId: "bad\n")).code == SseErrorCode.InvalidMetadata)
        @Expect(@AssertThrows[SseException](SseDecoder(limits: SseLimits(maximumIdBytes: 1), lastEventId: "xx")).code == SseErrorCode.IdLimit)
    }

    /* Every byte budget is checked at exactly the bound and one byte over. */
    @TestCase
    func eachLimitIsExactAndOneOverIncludingCommentAndUnknownFields(): Unit {
        /* Line bound: "data: x" is 7 raw bytes; an 8th byte is refused. */
        let exactLine = SseDecoder(limits: SseLimits(maximumLineBytes: 7))
        @Expect(exactLine.decode("data: x\n\n".toArray()).event.getOrThrow().data, "x")
        exactLine.close()
        let overLine = SseDecoder(limits: SseLimits(maximumLineBytes: 6))
        @Expect(@AssertThrows[SseException](overLine.decode("data: x\n\n".toArray())).code == SseErrorCode.LineLimit)
        @Expect(overLine.retainedBytes, 0u64)

        /* Block bound: "data:x\n\n" is 8 bytes including both terminators. */
        let exactBlock = SseDecoder(limits: SseLimits(maximumEventBytes: 8))
        @Expect(exactBlock.decode("data:x\n\n".toArray()).event.getOrThrow().data, "x")
        exactBlock.close()
        let overBlock = SseDecoder(limits: SseLimits(maximumEventBytes: 7))
        @Expect(@AssertThrows[SseException](overBlock.decode("data:x\n\n".toArray())).code == SseErrorCode.EventLimit)

        /* Field bound counts comments and unknown names alike. */
        let exactFields = SseDecoder(limits: SseLimits(maximumFieldsPerEvent: 3))
        @Expect(exactFields.decode(":a\nunknown\n:b\n\n".toArray()).event.isNone())
        exactFields.close()
        let overFields = SseDecoder(limits: SseLimits(maximumFieldsPerEvent: 3))
        @Expect(@AssertThrows[SseException](overFields.decode(":a\nunknown\n:b\n:c\n".toArray())).code ==
            SseErrorCode.FieldLimit)

        /* Cursor bound counts replacement-expanded bytes, not wire bytes. */
        let exactId = SseDecoder(limits: SseLimits(maximumIdBytes: 3))
        @Expect(exactId.decode([105u8, 100u8, 58u8, 255u8, 10u8, 10u8]).event.isNone())
        exactId.close()
        let overId = SseDecoder(limits: SseLimits(maximumIdBytes: 2))
        @Expect(@AssertThrows[SseException](overId.decode([105u8, 100u8, 58u8, 255u8, 10u8])).code ==
            SseErrorCode.IdLimit)

        /* No-progress counts actual wire bytes, BOM included. */
        let exactProgress = SseDecoder(limits: SseLimits(maximumBytesWithoutEvent: 4))
        @Expect(exactProgress.decode("\n\n\n\n".toArray()).event.isNone())
        @Expect(@AssertThrows[SseException](exactProgress.decode("\n".toArray())).code == SseErrorCode.NoProgress)
        exactProgress.close()
        let progress = SseDecoder(limits: SseLimits(maximumBytesWithoutEvent: 5))
        @Expect(progress.decode("\u{feff}\n\n".toArray()).event.isNone())
        @Expect(@AssertThrows[SseException](progress.decode("\n".toArray())).code == SseErrorCode.NoProgress)
        progress.close()
    }

    /* A split decode must match one whole-window decode, event for event. */
    @TestCase
    func everyCutMatchesWholeWindowDecodeAndReportsRelativeConsumption(): Unit {
        let corpus = [
            "\u{feff}data: €😀\r\nid: a\r\nretry: 15\r\nevent: named\r\n\r\ndata:\r\rdata: tail\n\n",
            "id: a\n\nevent: discard\n\n:heartbeat\runknown\r\ndata:  spaced\ndata\nid: bad\u{0000}id\n\nid\n\n",
            "data: first\n\ndata: second\n\ndata: incomplete\nid: uncommitted\n"
        ]
        for (text in corpus) {
            @Assert(sseTrace(text.toArray(), [text.toArray().size]), sseTrace(text.toArray(), sseCutByOne(text.toArray())))
        }
    }

}

@Test
class SseMalformedCorpusTest {
    @TestCase
    func boundedFailureCorpusIsIndependentOfCuts(): Unit {
        let cases = [
            ("data:12345678901234567".toArray(), SseLimits(maximumLineBytes: 16), "error:line"),
            (":a\nunknown\n:b\n".toArray(), SseLimits(maximumFieldsPerEvent: 2), "error:field"),
            ("\n\n\n\n\n".toArray(), SseLimits(maximumBytesWithoutEvent: 4), "error:progress"),
            ("x:1234567".toArray(), SseLimits(maximumEventBytes: 8), "error:event"),
            ([105u8, 100u8, 58u8, 255u8, 255u8, 10u8], SseLimits(maximumIdBytes: 3), "error:id")
        ]
        for ((bytes, limits, expected) in cases) {
            @Assert(sseTrace(bytes, [bytes.size], limits: limits), expected)
            for (cut in 0..=bytes.size) {
                @Assert(sseTrace(bytes, [cut, bytes.size], limits: limits), expected)
            }
            @Assert(sseTrace(bytes, Array<Int64>(bytes.size, { index => index + 1 }), limits: limits), expected)
        }
    }

    @TestCase
    func everyTruncationOfAWholeEventDispatchesNothing(): Unit {
        let wire = "event: named\nid: cursor\ndata: payload\n\n".toArray()
        for (cut in 0..wire.size) {
            let decoder = SseDecoder()
            @Expect(decoder.decode(wire, length: Some(cut)).event.isNone())
            decoder.finish()
            @Expect(decoder.lastEventId, "")
            decoder.close()
        }
        let complete = SseDecoder()
        let event = complete.decode(wire).event.getOrThrow()
        @Expect(event.data, "payload")
        @Expect(event.lastEventId, "cursor")
        complete.finish()
        @Expect(complete.lastEventId, "cursor")
        complete.close()
    }
}

private func sseCutByOne(bytes: Array<Byte>): Array<Int64> {
    Array<Int64>(bytes.size, { index => index + 1 })
}

/*
 * Deterministic trace of one decode session. Chunking is the only variable:
 * the same bytes must produce the same events, cursor, retry and failure code
 * for every cut list, because the decoder is incremental.
 */
private func sseTrace(bytes: Array<Byte>, ends: Array<Int64>,
    limits!: SseLimits = SseLimits(maximumLineBytes: 1024, maximumEventBytes: 4096, maximumIdBytes: 256,
        maximumBytesWithoutEvent: 4096)): String {
    let decoder = SseDecoder(limits: limits)
    var trace = ""
    var offset: Int64 = 0
    var guard: Int64 = 0
    try {
        for (end in ends) {
            while (offset < end) {
                guard++
                if (guard > 10000000) { throw IllegalStateException("sse trace did not terminate") }
                let result = decoder.decode(bytes, offset: offset, length: end - offset)
                if (result.consumed <= 0 || result.consumed > end - offset) {
                    throw IllegalStateException("decoder consumed outside its input window")
                }
                offset += result.consumed
                match (result.event) {
                    case Some(event) =>
                        trace += "${event.data.size}:${event.data}${event.eventType.size}:${event.eventType}" +
                            "${event.lastEventId.size}:${event.lastEventId};"
                    case None => ()
                }
                if (decoder.retainedBytes > limits.maximumRetainedBytes) {
                    throw IllegalStateException("decoder retained more than its reservation")
                }
            }
        }
        if (offset != bytes.size) { throw IllegalStateException("test did not consume the full corpus") }
        decoder.finish()
        trace += "cursor=${decoder.lastEventId};retry="
        match (decoder.retryMilliseconds) {
            case Some(value) => trace += "${value}"
            case None => trace += "none"
        }
    } catch (error: SseException) {
        if (decoder.retainedBytes != 0u64) { throw IllegalStateException("failure retained decoder storage") }
        trace = "error:" + match (error.code) {
            case SseErrorCode.LineLimit => "line"
            case SseErrorCode.EventLimit => "event"
            case SseErrorCode.FieldLimit => "field"
            case SseErrorCode.NoProgress => "progress"
            case SseErrorCode.IdLimit => "id"
            case _ => throw IllegalStateException("unexpected decoder failure")
        }
    }
    decoder.close()
    if (decoder.retainedBytes != 0u64) { throw IllegalStateException("close retained decoder storage") }
    trace
}
