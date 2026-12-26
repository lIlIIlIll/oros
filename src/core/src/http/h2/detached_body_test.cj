internal package oros.http.h2

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class Http2DetachedBodyTest {
    @TestCase
    func oneSlotServesSuccessorWithoutRefundingUnreadBytes(): Unit {
        let flow = Http2FlowController(limits: Http2Limits(maxConcurrentStreams: 1u32))
        let first = Http2StreamId(1u32)
        flow.openStream(first); flow.receiveData(first, 5)
        let suffix = flow.detachBody(first)
        let next = Http2StreamId(3u32)
        flow.openStream(next); flow.receiveData(next, 3)
        @Expect(flow.activeStreamCount, 1); @Expect(flow.bufferedReceiveBytes, 8)
        @Expect(flow.receiveConnectionAvailable, 65527)
        @Expect(suffix.consume(2).isEmpty())
        let excess = @AssertThrows[IllegalArgumentException](suffix.consume(4))
        @Expect(excess.message.contains("credit")); @Expect(flow.bufferedReceiveBytes, 6)
        let returned = suffix.discard()
        @Assert(returned.size == 1); @Expect(returned[0].header.streamId.value, 0u32)
        @Expect(decodeHttp2WindowUpdate(returned[0]), 5u32); @Expect(suffix.discard().isEmpty())
        @Expect(flow.bufferedReceiveBytes, 3); @Expect(flow.receiveConnectionAvailable, 65532)
        let other = flow.detachBody(next)
        flow.close(); @Expect(other.consume(3).isEmpty()); @Expect(flow.bufferedReceiveBytes, 0)
    }

    @TestCase
    func lateDataDebitsOnlyConnectionAndFlushesAtZeroWithoutForgivingOverflow(): Unit {
        let flow = Http2FlowController()
        let live = Http2StreamId(3u32)
        flow.openStream(live); flow.receiveData(live, 65530)
        @Expect(flow.discardClosedData(4).isEmpty()); @Expect(flow.receiveConnectionAvailable, 1)
        let failure = @AssertThrows[Http2ProtocolException](flow.discardClosedData(2))
        @Expect(match (failure.code) { case Http2ErrorCode.FlowControlError => true; case _ => false })
        @Expect(match (failure.scope) { case Http2ErrorScope.Connection => true; case _ => false })
        @Expect(flow.receiveConnectionAvailable, 1)
        let updates = flow.discardClosedData(1)
        @Assert(updates.size == 1); @Expect(updates[0].header.streamId.value, 0u32)
        @Expect(decodeHttp2WindowUpdate(updates[0]), 5u32)
        @Expect(flow.receiveConnectionAvailable, 5); @Expect(flow.activeStreamCount, 1)
        @Expect(flow.snapshot(live).bufferedReceiveBytes, 65530)
    }
}
