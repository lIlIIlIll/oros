package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.http.h2.{Http2ConnectionRole, Http2FlowController, Http2FrameParser, Http2StreamRegistry}
@When[test]
import oros.io.{DirectMemoryStream, IOOptions}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func boundedDataWrite(limits: Http2ConnectionLimits, prefix: Int64): Unit {
    spawnScoped {
        let wire = DirectMemoryStream()
        let scheduler = Http2WriteScheduler(wire, limits: limits, clock: wire.clock)
        let state = Http2StreamRegistry(Http2ConnectionRole.Client).openLocal()
        let flow = Http2FlowController()
        flow.openStream(state.id)
        let stream = Http2Stream(state.id, flow, scheduler, state, limits, wire.clock)
        let run = spawnScoped { scheduler.run() }
        let source = ByteView("abcdef")
        try {
            if (prefix == 0) {
                let _ = @AssertThrows[Http2WriteQueueFullException](stream.output().write(source, options: IOOptions()))
            } else {
                @Expect(stream.output().write(source, options: IOOptions()), prefix)
            }
        } finally { scheduler.close(); let _ = run.await() }
        let encoded = wire.takeBytes()
        if (prefix == 0) { @Expect(encoded.isEmpty()) }
        else {
            let frames = Http2FrameParser().feed(encoded)
            @Expect(frames.size, 1)
            @Expect(frames[0].header.streamId.value, state.id.value)
            @Expect(frames[0].payload, source.slice(0, prefix).toArray())
        }
        @Expect(flow.pendingPermitCount, 0)
        @Expect(flow.sendConnectionAvailable, 65535 - prefix)
        @Expect(scheduler.retainedBufferBytes, 0u64)
    }.await()
}

@When[test]
@Test
func aDataPrefixFitsTheWireEnvelopeBeforeTakingFlowCredit(): Unit {
    boundedDataWrite(Http2ConnectionLimits(maxRetainedDataBytes: 12u64), 3)
    boundedDataWrite(Http2ConnectionLimits(maxPendingWriteBytes: 24u64, reservedControlBytes: 10u64), 5)
    boundedDataWrite(Http2ConnectionLimits(maxRetainedDataBytes: UInt64.Max, maxPendingWriteBytes: UInt64.Max), 6)
    boundedDataWrite(Http2ConnectionLimits(maxRetainedDataBytes: 9u64), 0)
    boundedDataWrite(Http2ConnectionLimits(maxPendingWriteBytes: 18u64, reservedControlBytes: 9u64), 0)
}

@When[test]
@Test
func pendingWriteBoundsHaveAnExplicitDefaultAndRejectZeroSlots(): Unit {
    @Expect(Http2ConnectionLimits().maxPendingWriteBytes, 1048576u64)
    let _ = @AssertThrows[IllegalArgumentException](Http2ConnectionLimits(maxPendingWrites: 0u32))
}

@When[test]
@Test
func serializedDataOwnsThePermittedPrefixRatherThanBorrowingTheSourceArray(): Unit {
    let wire = DirectMemoryStream()
    let scheduler = Http2WriteScheduler(wire, clock: wire.clock)
    let flow = Http2FlowController()
    let id = Http2StreamRegistry(Http2ConnectionRole.Client).openLocal().id
    flow.openStream(id)
    let permit = flow.tryReserveSend(id, 2).getOrThrow()
    let bytes = [b'x', b'a', b'b', b'z']
    let ticket = scheduler.enqueueDataChecked(ByteView(bytes).slice(1, 3), permit, { => () })
    bytes[1] = b'c'
    bytes[2] = b'd'
    scheduler.close()
    let _ = scheduler.run()
    @Expect(ticket.awaitData(2, IOOptions()), Some(2))
    let frames = Http2FrameParser().feed(wire.takeBytes())
    @Expect(frames.size, 1)
    @Expect(frames[0].header.streamId.value, id.value)
    @Expect(frames[0].payload, [b'a', b'b'])
    @Expect(flow.sendConnectionAvailable, 65533)
}
