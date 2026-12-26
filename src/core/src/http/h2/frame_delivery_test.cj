internal package oros.http.h2

@When[test]
import std.collection.ArrayList
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
func sameReadDispatchEstablishesAuthorityBeforeTheNextDataAllocation(): Unit {
    let admission = FrameDeliveryAdmission()
    admission.canRetain = false
    let parser = Http2FrameParser(Http2Limits(), Some(admission))
    let input = frameBatch([
        deliveryFrame(Http2FrameType.Headers, 1u32, [0x82u8]),
        deliveryFrame(Http2FrameType.Data, 1u32, [b'a', b'b'])
    ])
    let delivered = ArrayList<Http2Frame>()
    parser.consume(input, 1, input.size - 1, { frame =>
        if (http2FrameTypeCode(frame.header.frameType) == 1u8) {
            @Expect(admission.retained, 0u64)
            admission.canRetain = true
        }
        delivered.add(frame)
    })
    @Expect(delivered.size, 2)
    @Expect(admission.attempts == 1 && admission.retained == 2u64)
    let body = delivered[1]
    @Expect(!body.wasReceiveRejected)
    input[input.size - 2] = b'z'
    @Expect(body.payload, [b'a', b'b'])
    let (view, claim) = body.takeDataBody(0, 2)
    let _ = @AssertThrows[IllegalStateException](body.payload)
    body.releaseUnclaimedDataClaim()
    @Expect(admission.retained, 2u64)
    @Expect(view.toArray(), [b'a', b'b'])
    claim.getOrThrow().release()
    @Expect(admission.retained, 0u64)
}

@When[test]
@Test
func refusedPaddedDataRetainsOnlyTheLeadNeededForProtocolValidation(): Unit {
    let admission = FrameDeliveryAdmission()
    admission.canRetain = false
    let parser = Http2FrameParser(Http2Limits(), Some(admission))
    let header = Http2FrameHeader(5u32, Http2FrameType.Data, Http2Flags(raw: 8u8), Http2StreamId(1u32))
    let valid = parser.feed(serializeHttp2Frame(Http2Frame(header, [2u8, b'a', b'b', 0u8, 0u8])))[0]
    @Expect(valid.wasReceiveRejected && valid.payload.isEmpty())
    let (offset, length) = valid.dataRange()
    @Expect(offset == 1 && length == 2)
    let invalid = parser.feed(serializeHttp2Frame(Http2Frame(header, [5u8, 0u8, 0u8, 0u8, 0u8])))[0]
    let error = @AssertThrows[Http2ProtocolException](invalid.dataRange())
    @Expect(http2ErrorCodeToWire(error.code), 1u32)
    @Expect(admission.attempts == 2 && admission.retained == 0u64)
}

@When[test]
@Test
func dispatchFailureReleasesOnlyTheUnclaimedFrameAndStopsBeforeLaterAdmission(): Unit {
    let admission = FrameDeliveryAdmission()
    let parser = Http2FrameParser(Http2Limits(), Some(admission))
    let input = frameBatch([
        deliveryFrame(Http2FrameType.Data, 1u32, [b'a']),
        deliveryFrame(Http2FrameType.Data, 3u32, [b'b', b'c']),
        deliveryFrame(Http2FrameType.Data, 5u32, [b'd', b'e', b'f'])
    ])
    let diagnostic = IllegalStateException("the frame's consumer refused ownership")
    let retained = [None<Http2DataClaim>]
    try {
        let raised = @AssertThrows[IllegalStateException](parser.consume(input, 1, input.size - 1, { frame =>
            if (frame.header.streamId.value == 3u32) { throw diagnostic }
            retained[0] = frame.takeDataClaim()
        }))
        @Expect(refEq(raised, diagnostic))
        @Expect(admission.attempts == 2 && admission.retained == 1u64)
        @Expect(!parser.hasIncompleteFrame())
        let _ = @AssertThrows[IllegalStateException](parser.feed([]))
    } finally { if (let Some(claim) <- retained[0]) { claim.release() } }
    @Expect(admission.retained, 0u64)
}

@When[test]
private class FrameDeliveryAdmission <: Http2ReceiveAdmission {
    var canRetain = true
    var attempts = 0
    var retained = 0u64

    public func tryAdmitData(_: Http2StreamId, bytes: UInt64): ?Http2DataClaim {
        attempts++
        if (!canRetain) { return None }
        let claim = FrameDeliveryClaim(this, bytes)
        retained += bytes
        Some(claim)
    }
}

@When[test]
private class FrameDeliveryClaim <: Http2DataClaim {
    private let owner: FrameDeliveryAdmission
    private var bytes: UInt64

    init(owner: FrameDeliveryAdmission, bytes: UInt64) { this.owner = owner; this.bytes = bytes }

    public func release(): Unit {
        owner.retained -= bytes
        bytes = 0u64
    }
}

@When[test]
private func deliveryFrame(kind: Http2FrameType, id: UInt32, payload: Array<Byte>): Http2Frame {
    Http2Frame(Http2FrameHeader(UInt32(payload.size), kind, Http2Flags(), Http2StreamId(id)), payload)
}

@When[test]
private func frameBatch(frames: Array<Http2Frame>): Array<Byte> {
    let input = ArrayList<Byte>()
    input.add(0xffu8)
    for (frame in frames) { for (byte in serializeHttp2Frame(frame)) { input.add(byte) } }
    input.add(0xffu8)
    input.toArray()
}
