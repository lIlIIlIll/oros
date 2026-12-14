internal package oros.http.h2

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
func rejectedHeaderBatchDoesNotPublishIndexesOrConsumePendingCapacity(): Unit {
    let encoder = HpackEncoder()
    let decoder = HpackDecoder()
    let field = HpackFieldEncoding(HpackHeaderField("x-state", "retained"))
    encoder.updatePeerTableCapacity(0u64)
    encoder.updatePeerTableCapacity(128u64)
    let refused = IllegalStateException("not queued")
    let failure = @AssertThrows[IllegalStateException](encoder.encodeAndPublish<Unit>([field], { _ => throw refused }))
    @Expect(refEq(failure, refused))
    let wire = encoder.encode([field])
    let low = decodeHpackInteger(wire, 0, 5u8)
    @Expect(low.value, 0u64)
    @Expect(decodeHpackInteger(wire, low.nextOffset, 5u8).value, 128u64)
    @Expect(decoder.decode(wire)[0].value, "retained")
    let next = encoder.encode([field])
    @Expect(next.size, 1)
    @Expect(decoder.decode(next)[0].name, "x-state")
}

@When[test]
@Test
func partiallyEncodedOversizedBlockDoesNotLeakADynamicIndex(): Unit {
    let limits = Http2Limits(maxHeaderBlockBytes: 16u32)
    let encoder = HpackEncoder(limits: limits)
    let field = HpackFieldEncoding(HpackHeaderField("x-a", "one"))
    let longField = HpackFieldEncoding(HpackHeaderField("x-b", "this value exceeds the entire encoded budget"))
    let _ = @AssertThrows[HpackException](encoder.encode([field, longField]))
    @Expect(HpackDecoder(limits: limits).decode(encoder.encode([field]))[0].value, "one")
}
