package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.http.h2.*
@When[test]
import oros.io.{DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ShrinkOutput <: DirectWriter {
    private let time = SystemClock()
    let bytes = ByteBuffer()
    public prop clock: Clock { get() { time } }
    public func write(input: ByteView, options!: IOOptions): Int64 { bytes.append(input); input.size }
}

@When[test]
@Test
class Http2SendShrinkTest {
    @TestCase
    func queuedDataWithInvalidatedWindowReservesSmallerPrefixWithoutSendingTwice(): Unit {
        spawnScoped {
            let sink = ShrinkOutput(); let scheduler = Http2WriteScheduler(sink)
            let state = Http2StreamRegistry(Http2ConnectionRole.Client).openLocal()
            let flow = Http2FlowController(); flow.openStream(state.id)
            let stream = Http2Stream(state.id, flow, scheduler, state, Http2ConnectionLimits(), sink.clock)
            let write = spawnScoped { stream.output().write(ByteView("abc"), options: IOOptions()) }
            scheduler.awaitQueuedForTest()
            @Expect(flow.snapshot(stream.id).reservedSendBytes, 3)
            flow.applyPeerSettings(Http2SettingsUpdate(Http2SettingsSnapshot(4096u32, true, 100u32, 2u32,
                16384u32, 65536u32), 0, http2SettingsAck()))
            let pump = spawnScoped { scheduler.run() }
            try { @Expect(write.await(), 2) } finally { scheduler.close(); let _ = pump.await() }
            @Expect(sink.bytes.takeArray(), [0u8, 0, 2, 0, 0, 0, 0, 0, 1, 97, 98])
            @Expect(scheduler.retainedBufferBytes, 0u64); @Expect(flow.pendingPermitCount, 0)
            @Expect(flow.sendConnectionAvailable, 65533); @Expect(flow.snapshot(stream.id).sendWindow, 0)
        }.await()
    }

    @TestCase
    func callerCancellationRetiresAnAlreadyReservedButShrinkBlockedDataWrite(): Unit {
        spawnScoped {
            let sink = ShrinkOutput(); let scheduler = Http2WriteScheduler(sink)
            let state = Http2StreamRegistry(Http2ConnectionRole.Client).openLocal()
            let flow = Http2FlowController(); flow.openStream(state.id)
            let stream = Http2Stream(state.id, flow, scheduler, state, Http2ConnectionLimits(), sink.clock)
            let stop = CancellationSource()
            try {
                let attempt = spawnScoped {
                    @AssertThrows[IOException](stream.output().write(ByteView("a"), options: IOOptions(token: stop.token)))
                }
                scheduler.awaitQueuedForTest()
                flow.applyPeerSettings(Http2SettingsUpdate(Http2SettingsSnapshot(4096u32, true, 100u32, 0u32,
                    16384u32, 65536u32), 0, http2SettingsAck()))
                @Expect(flow.snapshot(stream.id).sendWindow, 0)
                @Expect(flow.snapshot(stream.id).reservedSendBytes, 1)
                stop.cancel()
                let failure = attempt.await()
                @Expect(failure.kind, IOErrorKind.Cancelled)
                @Expect(failure.transferred, 0)
                @Expect(flow.pendingPermitCount, 0)
                @Expect(flow.snapshot(stream.id).reservedSendBytes, 0)
                @Expect(flow.sendConnectionAvailable, 65535)
                @Expect(scheduler.retainedBufferBytes, 0u64)
                @Expect(sink.bytes.takeArray().isEmpty())
            } finally { scheduler.abort() }
        }.await()
    }

    @TestCase
    func cancelledTicketReturnsItsExactPermitAfterShrinkBeforeAnyWireWrite(): Unit {
        spawnScoped {
            let sink = ShrinkOutput(); let scheduler = Http2WriteScheduler(sink)
            let id = Http2StreamId(1u32); let flow = Http2FlowController()
            applySendWindow(flow, 1u32); flow.openStream(id)
            let permit = flow.tryReserveSend(id, 1).getOrThrow()
            let frame = Http2Frame(Http2FrameHeader(1u32, Http2FrameType.Data, Http2Flags(), id), [b'a'])
            let ticket = scheduler.enqueueReservedData(frame, permit)
            applySendWindow(flow, 0u32)
            @Expect(flow.snapshot(id).sendWindow, 0)
            @Expect(flow.snapshot(id).reservedSendBytes, 1)
            @Expect(!permit.beginSend())
            let stop = CancellationSource()
            try {
                let waiting = spawnScoped {
                    @AssertThrows[IOException](ticket.awaitData(1, IOOptions(token: stop.token)))
                }
                stop.cancel()
                let failure = waiting.await()
                @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
                match (permit.state) {
                    case Http2SendPermitState.Cancelled => ()
                    case _ => throw IllegalStateException("the original DATA permit was not cancelled")
                }
                @Expect(flow.pendingPermitCount, 0)
                @Expect(flow.snapshot(id).reservedSendBytes, 0)
                @Expect(flow.sendConnectionAvailable, 65535)
                @Expect(scheduler.retainedBufferBytes, 0u64)
                @Expect(sink.bytes.takeArray().isEmpty())
            } finally { scheduler.abort() }
        }.await()
    }

    @TestCase
    func streamWindowUpdateResumesTheOriginalDataWriteAfterItsShrinkBlockedClaim(): Unit {
        spawnScoped {
            let sink = ShrinkOutput(); let scheduler = Http2WriteScheduler(sink)
            let state = Http2StreamRegistry(Http2ConnectionRole.Client).openLocal()
            let flow = Http2FlowController()
            applySendWindow(flow, 1u32); flow.openStream(state.id)
            let stream = Http2Stream(state.id, flow, scheduler, state, Http2ConnectionLimits(), sink.clock)
            let write = spawnScoped { stream.output().write(ByteView("a"), options: IOOptions()) }
            scheduler.awaitQueuedForTest()
            @Expect(flow.snapshot(stream.id).reservedSendBytes, 1)
            applySendWindow(flow, 0u32)
            let pump = spawnScoped { scheduler.run() }
            try {
                awaitHttp2SendWaiters(flow, 1)
                @Expect(flow.pendingPermitCount, 0)
                @Expect(flow.snapshot(stream.id).sendWindow, 0)
                @Expect(sink.bytes.takeArray().isEmpty())
                flow.receiveWindowUpdate(encodeHttp2WindowUpdate(stream.id, 1u32))
                @Expect(write.await(), 1)
                @Expect(flow.snapshot(stream.id).sendWindow, 0)
                @Expect(flow.pendingPermitCount, 0)
                @Expect(scheduler.retainedBufferBytes, 0u64)
            } finally { flow.close(); scheduler.close(); let _ = pump.await() }
            @Expect(sink.bytes.takeArray(), [0u8, 0, 1, 0, 0, 0, 0, 0, 1, b'a'])
        }.await()
    }
}

@When[test]
private func applySendWindow(flow: Http2FlowController, window: UInt32): Unit {
    let peer = Http2SettingsSnapshot(4096u32, true, 100u32, window, 16384u32, 65536u32)
    flow.applyPeerSettings(Http2SettingsUpdate(peer, 0, http2SettingsAck()))
}
