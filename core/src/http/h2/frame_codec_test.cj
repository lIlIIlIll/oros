/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/frame_codec_test.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2`. Upstream's `transportWriterHandlesRepeatedPartialWrites`
 * depended on a duplex transport; this slice has none, so that case is replaced
 * by the equivalent record of the wire bytes plus the DATA-admission cases the
 * connection package will consume. `parserRefusesUnbudgetedDataBeforeRetainingItsPayload`
 * keeps its assertions against the narrow `Http2ReceiveAdmission` seam.
 */
internal package oros.http.h2

@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class Http2FrameCodecTest {
    @TestCase
    func everyRequiredFrameEnvelopeRoundTrips(): Unit {
        let frames = [
            frame(Http2FrameType.Settings, 0u32, [0, 1, 0, 0, 0, 0]),
            frame(Http2FrameType.Headers, 1u32, [1, 2, 3]),
            frame(Http2FrameType.Data, 1u32, [4, 5]),
            frame(Http2FrameType.Continuation, 1u32, [6]),
            frame(Http2FrameType.WindowUpdate, 1u32, [0, 0, 0, 1]),
            frame(Http2FrameType.RstStream, 1u32, [0, 0, 0, 8]),
            frame(Http2FrameType.GoAway, 0u32, [0, 0, 0, 1, 0, 0, 0, 0]),
            frame(Http2FrameType.Ping, 0u32, [0, 1, 2, 3, 4, 5, 6, 7])
        ]
        for (expected in frames) {
            let decoded = Http2FrameParser().feed(serializeHttp2Frame(expected))
            @Expect(decoded.size, 1)
            expectSameFrame(decoded[0], expected)
        }
    }

    @TestCase
    func parserAcceptsEverySingleByteBoundaryAndMultipleFrames(): Unit {
        let first = frame(Http2FrameType.Headers, 1u32, [10, 11, 12, 13])
        let second = frame(Http2FrameType.Data, 1u32, [20, 21, 22])
        let wire = concatenate(serializeHttp2Frame(first), serializeHttp2Frame(second))
        let parser = Http2FrameParser()
        let decoded = ArrayList<Http2Frame>()
        for (value in wire) {
            for (completed in parser.feed([value])) { decoded.add(completed) }
        }
        @Expect(decoded.size, 2)
        @Expect(!parser.hasIncompleteFrame())
        expectSameFrame(decoded[0], first)
        expectSameFrame(decoded[1], second)
    }

    @TestCase
    func incompleteInputStaysBoundedUntilCompletion(): Unit {
        let parser = Http2FrameParser()
        @Expect(parser.feed([0, 0, 3, 0, 0, 0, 0, 0]).isEmpty())
        @Expect(parser.hasIncompleteFrame())
        @Expect(parser.feed([1, 7, 8]).isEmpty())
        let completed = parser.feed([9])
        @Expect(completed.size, 1)
        let expected: Array<Byte> = [7, 8, 9]
        @Expect(completed[0].payload, expected)
        @Expect(!parser.hasIncompleteFrame())
    }

    @TestCase
    func oversizedFrameFailsBeforePayloadBufferingAndParserBecomesTerminal(): Unit {
        let parser = Http2FrameParser()
        var rejected = false
        try {
            let _ = parser.feed([0, 0x40, 1, 0, 0, 0, 0, 0, 1])
        } catch (error: Http2ProtocolException) {
            rejected = sameHttp2Error(error.code, Http2ErrorCode.FrameSizeError)
        }
        @Expect(rejected)
        var terminal = false
        try { let _ = parser.feed([]) } catch (_: IllegalStateException) { terminal = true }
        @Expect(terminal)
    }

    @TestCase
    func reservedBitIsIgnoredOnReadAndClearedOnWrite(): Unit {
        let parser = Http2FrameParser()
        let decoded = parser.feed([0, 0, 0, 0, 0, 0x80, 0, 0, 1])
        @Expect(decoded.size, 1)
        @Expect(decoded[0].header.streamId.value, 1u32)
        @Expect(serializeHttp2Frame(decoded[0])[5], 0u8)
    }

    @TestCase
    func unknownFramesAndFlagsRoundTripWithoutInterpretation(): Unit {
        let expected = frame(Http2FrameType.Unknown(0xf0u8), 0u32, [1, 2], flags: 0xffu8)
        let decoded = Http2FrameParser().feed(serializeHttp2Frame(expected))
        @Expect(decoded.size, 1)
        @Expect(http2FrameTypeCode(decoded[0].header.frameType), 0xf0u8)
        @Expect(decoded[0].header.flags.raw, 0xffu8)
        let expectedPayload: Array<Byte> = [1, 2]
        @Expect(decoded[0].payload, expectedPayload)
    }

    @TestCase
    func serializationIsByteExactAndReparsable(): Unit {
        let expected = frame(Http2FrameType.Data, 3u32, [1, 2, 3, 4, 5])
        let wire = serializeHttp2Frame(expected)
        @Expect(wire.size, 14)
        @Expect(wire[0], 0u8)
        @Expect(wire[1], 0u8)
        @Expect(wire[2], 5u8)
        @Expect(wire[3], 0u8)
        @Expect(wire[8], 3u8)
        let reparsed = Http2FrameParser().feed(wire)
        @Expect(reparsed.size, 1)
        expectSameFrame(reparsed[0], expected)
    }

    @TestCase
    func parserRefusesUnbudgetedDataBeforeRetainingItsPayload(): Unit {
        let ledger = TestReceiveAdmission(4u64)
        // Upstream pre-reserved the whole allowance, so the first DATA frame
        // must be refused rather than queued.
        @Expect(ledger.preReserve(4u64))
        let parser = Http2FrameParser(Http2Limits(), Some(ledger))
        let wire = serializeHttp2Frame(frame(Http2FrameType.Data, 1u32, [1, 2, 3, 4]))

        let rejected = parser.feed(wire)
        @Expect(rejected.size, 1)
        @Expect(rejected[0].wasReceiveRejected)
        @Expect(rejected[0].payload.isEmpty())
        @Expect(ledger.admitted, 0u64)

        @Expect(ledger.releaseHeld(4u64))
        let admitted = parser.feed(wire)
        let expectedPayload: Array<Byte> = [1, 2, 3, 4]
        @Expect(admitted.size, 1)
        @Expect(!admitted[0].wasReceiveRejected)
        @Expect(admitted[0].payload, expectedPayload)
        @Expect(ledger.admitted, 4u64)
        admitted[0].releaseUnclaimedDataClaim()
        @Expect(ledger.released, 4u64)
    }

    @TestCase
    func dataClaimTransfersOnceAndOwnsItsRelease(): Unit {
        let ledger = TestReceiveAdmission(16u64)
        let parser = Http2FrameParser(Http2Limits(), Some(ledger))
        let admitted = parser.feed(serializeHttp2Frame(frame(Http2FrameType.Data, 1u32, [9, 9, 9])))[0]
        let claim = admitted.takeDataClaim().getOrThrow()
        var duplicated = false
        try { let _ = admitted.takeDataClaim() } catch (_: IllegalStateException) {
            duplicated = true
        }
        @Expect(duplicated)
        admitted.releaseUnclaimedDataClaim()
        @Expect(ledger.released, 0u64)
        claim.release()
        claim.release()
        @Expect(ledger.released, 3u64)
    }

    @TestCase
    func partialDataFrameReleasesItsClaimWhenTheCallerStops(): Unit {
        let ledger = TestReceiveAdmission(8u64)
        let parser = Http2FrameParser(Http2Limits(), Some(ledger))
        let wire = serializeHttp2Frame(frame(Http2FrameType.Data, 1u32, [1, 2, 3, 4]))
        @Expect(parser.feed([wire[0], wire[1], wire[2], wire[3], wire[4], wire[5], wire[6], wire[7], wire[8]]).isEmpty())
        @Expect(parser.hasIncompleteFrame())
        @Expect(ledger.reserved, 4u64)
        parser.releasePartialFrame()
        @Expect(!parser.hasIncompleteFrame())
        @Expect(ledger.reserved, 0u64)
        @Expect(ledger.released, 4u64)
    }
}

@When[test]
private class TestReceiveAdmission <: Http2ReceiveAdmission {
    private let gate = Monitor()
    private let capacity: UInt64
    private var reservedBytes: UInt64 = 0u64
    private var releasedBytes: UInt64 = 0u64
    private var admittedBytes: UInt64 = 0u64

    init(capacity: UInt64) { this.capacity = capacity }

    prop reserved: UInt64 { get() { synchronized(gate) { reservedBytes } } }
    prop released: UInt64 { get() { synchronized(gate) { releasedBytes } } }
    prop admitted: UInt64 { get() { synchronized(gate) { admittedBytes } } }

    /** Pre-fills the allowance the way upstream reserved it before parsing. */
    func preReserve(bytes: UInt64): Bool {
        synchronized(gate) {
            if (bytes > capacity - reservedBytes) { return false }
            reservedBytes += bytes
            true
        }
    }

    /** Frees pre-filled capacity without counting it as an admitted payload. */
    func releaseHeld(bytes: UInt64): Bool {
        synchronized(gate) {
            if (bytes > reservedBytes) { return false }
            reservedBytes -= bytes
            true
        }
    }

    public func tryAdmitData(streamId: Http2StreamId, flowControlledBytes: UInt64): Option<Http2DataClaim> {
        let _ = streamId
        synchronized(gate) {
            if (flowControlledBytes > capacity - reservedBytes) { return None<Http2DataClaim> }
            reservedBytes += flowControlledBytes
            admittedBytes += flowControlledBytes
            Some(TestDataClaim(this, flowControlledBytes))
        }
    }

    func releaseClaim(bytes: UInt64): Unit {
        synchronized(gate) {
            reservedBytes -= bytes
            releasedBytes += bytes
        }
    }
}

@When[test]
private class TestDataClaim <: Http2DataClaim {
    private let owner: TestReceiveAdmission
    private let bytes: UInt64
    private var closed = false

    init(owner: TestReceiveAdmission, bytes: UInt64) {
        this.owner = owner
        this.bytes = bytes
    }

    public func release(): Unit {
        if (closed) { return }
        closed = true
        owner.releaseClaim(bytes)
    }
}

private func frame(
    frameType: Http2FrameType,
    streamId: UInt32,
    payload: Array<Byte>,
    flags!: Byte = 0u8
): Http2Frame {
    Http2Frame(
        Http2FrameHeader(UInt32(payload.size), frameType, Http2Flags(raw: flags), Http2StreamId(streamId)),
        payload
    )
}

private func concatenate(left: Array<Byte>, right: Array<Byte>): Array<Byte> {
    let output = ArrayList<Byte>()
    for (value in left) { output.add(value) }
    for (value in right) { output.add(value) }
    output.toArray()
}

private func expectSameFrame(left: Http2Frame, right: Http2Frame): Unit {
    @Expect(left.header.length, right.header.length)
    @Expect(http2FrameTypeCode(left.header.frameType), http2FrameTypeCode(right.header.frameType))
    @Expect(left.header.flags.raw, right.header.flags.raw)
    @Expect(left.header.streamId.value, right.header.streamId.value)
    @Expect(left.payload, right.payload)
}

private func sameHttp2Error(left: Http2ErrorCode, right: Http2ErrorCode): Bool {
    http2ErrorCodeToWire(left) == http2ErrorCodeToWire(right)
}
