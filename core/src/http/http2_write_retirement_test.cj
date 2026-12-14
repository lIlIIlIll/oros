package oros.http

@When[test]
import oros.http.h2.{Http2Flags, Http2FlowController, Http2Frame, Http2FrameHeader, Http2FrameType, Http2StreamId}
@When[test]
import oros.io.DirectMemoryStream
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
func failureAfterDataClaimReturnsItsBufferAndPermitBeforeNotification(): Unit {
    let wire = DirectMemoryStream()
    let scheduler = Http2WriteScheduler(wire, clock: wire.clock)
    let flow = Http2FlowController()
    let failedStream = Http2StreamId(1u32)
    let sibling = Http2StreamId(3u32)
    flow.openStream(failedStream)
    flow.openStream(sibling)
    let initial = flow.sendConnectionAvailable
    let remaining = flow.tryReserveSend(sibling, 7).getOrThrow()
    let permit = flow.tryReserveSend(failedStream, 3).getOrThrow()
    let data = Http2Frame(Http2FrameHeader(3u32, Http2FrameType.Data, Http2Flags(), failedStream), [1u8, 2u8, 3u8])
    let ticket = scheduler.enqueueReservedData(data, permit)
    scheduler.beforeDataPermitForTest = Some({ => throw IllegalStateException("writer lost its claim before send") })
    let observed = [false]
    ticket.whenTerminal { state =>
        match (state) {
            case Http2WriteState.Failed => ()
            case _ => throw IllegalStateException("the failed writer published success")
        }
        @Expect(scheduler.retainedBufferBytes, 0u64)
        @Expect(scheduler.retainedBytesFor(failedStream), 0u64)
        @Expect(flow.snapshot(failedStream).reservedSendBytes, 0)
        @Expect(flow.snapshot(failedStream).sendWindow, initial)
        @Expect(flow.pendingPermitCount, 1)
        @Expect(flow.sendConnectionAvailable, initial - 7)
        observed[0] = true
    }
    let _ = scheduler.run()
    @Expect(observed[0])
    @Expect(ticket.failure, "writer lost its claim before send")
    @Expect(wire.length(), 0)
    @Expect(remaining.cancel())
    @Expect(flow.pendingPermitCount, 0)
    @Expect(flow.sendConnectionAvailable, initial)
}
