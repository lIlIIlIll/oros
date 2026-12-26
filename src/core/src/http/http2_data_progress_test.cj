package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.http.h2.*
@When[test]
import oros.io.{DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class DataReceiptWriter <: DirectWriter {
    private let time = SystemClock()
    private let gate = Monitor()
    private let prefix: Int64
    private let second: (ByteView) -> Int64
    private var calls = 0
    init(prefix: Int64, second: (ByteView) -> Int64) { this.prefix = prefix; this.second = second }
    public prop clock: Clock { get() { time } }
    public func write(source: ByteView, options!: IOOptions): Int64 {
        let first = synchronized(gate) { calls++; gate.notifyAll(); calls == 1 }
        if (first) { prefix } else { second(source) }
    }
    func awaitSecond(): Unit { synchronized(gate) { while (calls < 2) { gate.wait() } } }
}

@When[test]
private class DataReceiptGate {
    private let gate = Monitor()
    private var released = false
    private var actual = Array<Byte>()
    func accept(view: ByteView): Int64 {
        synchronized(gate) {
            while (!released) { gate.wait() }
            actual = view.toArray()
        }
        view.size
    }
    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
    func bytes(): Array<Byte> { synchronized(gate) { actual } }
}

@When[test]
private func dataReceiptStream(scheduler: Http2WriteScheduler): Http2Stream {
    let state = Http2StreamRegistry(Http2ConnectionRole.Client).openLocal()
    let flow = Http2FlowController()
    flow.openStream(state.id)
    Http2Stream(state.id, flow, scheduler, state, Http2ConnectionLimits(), scheduler.clock)
}

@When[test]
@Test
class Http2DataProgressTest {
    @TestCase
    func stoppedBeforePublicationOrWhileQueuedConsumesNoCreditOrWireBytes(): Unit {
        let scheduler = Http2WriteScheduler(DataReceiptWriter(1, { _ => throw IllegalStateException("unexpected write") }))
        let stream = dataReceiptStream(scheduler)
        let frame = Http2Frame(Http2FrameHeader(1u32, Http2FrameType.Data, Http2Flags(), stream.id), [42u8])
        let stop = CancellationSource()
        let options = IOOptions(token: stop.token)
        let first = stream.flow.tryReserveSend(stream.id, 1).getOrThrow()
        let before = @AssertThrows[IOException](scheduler.enqueueDataChecked(ByteView([42u8]), first, { =>
            stop.cancel(); options.checkActive(scheduler.clock)
        }))
        @Expect(before.kind, IOErrorKind.Cancelled); @Expect(before.transferred, 0)
        @Expect(scheduler.pendingWrites, 0); @Expect(stream.flow.pendingPermitCount, 0)
        let second = stream.flow.tryReserveSend(stream.id, 1).getOrThrow()
        let ticket = scheduler.enqueueReservedData(frame, second)
        let queued = @AssertThrows[IOException](ticket.awaitData(1, options))
        @Expect(queued.kind, IOErrorKind.Cancelled); @Expect(queued.transferred, 0)
        @Expect(stream.flow.sendConnectionAvailable, 65535); @Expect(stream.flow.pendingPermitCount, 0)
        @Expect(scheduler.pendingWrites, 0); @Expect(scheduler.retainedBufferBytes, 0u64)
        scheduler.close(); let _ = scheduler.run()
    }

    @TestCase
    func stopDuringClaimedDataReturnsFullBodyCountOnlyAfterTransportFinishes(): Unit {
        spawnScoped {
            let held = DataReceiptGate()
            let transport = DataReceiptWriter(9, { view => held.accept(view) })
            let scheduler = Http2WriteScheduler(transport)
            let stream = dataReceiptStream(scheduler)
            let stop = CancellationSource()
            let pump = spawnScoped { scheduler.run() }
            let producer = spawnScoped { @AssertThrows[IOException](stream.output().write(ByteView("abc"), options: IOOptions(token: stop.token))) }
            try {
                transport.awaitSecond(); stop.cancel()
                let busy = @AssertThrows[IOException](stream.output().write(ByteView("z"), options: IOOptions()))
                @Expect(busy.kind, IOErrorKind.Busy)
            } finally { held.release(); scheduler.close() }
            let failure = producer.await(); let _ = pump.await()
            @Expect(failure.kind, IOErrorKind.Cancelled); @Expect(failure.transferred, 3)
            @Expect(held.bytes(), "abc".toArray()); @Expect(scheduler.retainedBufferBytes, 0u64)
        }.await()
    }

    @TestCase
    func transportFailureAfterStopKeepsItsNativeStatusAndBothCauses(): Unit {
        spawnScoped {
            let held = DataReceiptGate()
            let raw = IOException(IOErrorKind.BrokenPipe, 1, nativeStatus: 32)
            let transport = DataReceiptWriter(10, { view => let _ = held.accept(view); throw raw })
            let scheduler = Http2WriteScheduler(transport)
            let stream = dataReceiptStream(scheduler)
            let stop = CancellationSource()
            let pump = spawnScoped { scheduler.run() }
            let producer = spawnScoped { @AssertThrows[IOException](stream.output().write(ByteView("abc"), options: IOOptions(token: stop.token))) }
            try { transport.awaitSecond(); stop.cancel() } finally { held.release(); scheduler.close() }
            let failure = producer.await(); let _ = pump.await()
            @Expect(failure.kind, IOErrorKind.BrokenPipe); @Expect(failure.nativeStatus, 32)
            @Expect(failure.transferred, 2)
            let wire = (failure.causes[0] as IOException).getOrThrow()
            @Expect(refEq(wire.causes[0], raw))
            @Expect((failure.causes[1] as IOException).getOrThrow().kind, IOErrorKind.Cancelled)
        }.await()
    }

    @TestCase
    func onlyVerifiedDataOctetsSurviveTransportFaults(): Unit {
        for ((prefix, partial, expected, invalid) in [(2, 4, 0, false), (9, 2, 2, false), (10, 1, 2, false), (10, 3, 1, true)]) {
            spawnScoped {
                let raw = IOException(IOErrorKind.BrokenPipe, partial, nativeStatus: 32)
                let scheduler = Http2WriteScheduler(DataReceiptWriter(prefix, { _ => throw raw }))
                let stream = dataReceiptStream(scheduler)
                let pump = spawnScoped { scheduler.run() }
                try {
                    let failure = @AssertThrows[IOException](stream.output().write(ByteView("abc"), options: IOOptions()))
                    @Expect(failure.transferred, expected)
                    @Expect(failure.kind, if (invalid) { IOErrorKind.Faulted } else { IOErrorKind.BrokenPipe })
                    @Expect(failure.nativeStatus, if (invalid) { 0 } else { 32 })
                    let wire = (failure.causes[0] as IOException).getOrThrow()
                    @Expect(refEq(wire.causes[0], raw))
                    @Expect(scheduler.retainedBufferBytes, 0u64)
                } finally { scheduler.close(); let _ = pump.await() }
            }.await()
        }
    }

    @TestCase
    func originalNonIoTransportFailureIsNotInventedAsZeroProgress(): Unit {
        spawnScoped {
            let cause = IllegalStateException("transport failed outside the progress contract")
            let scheduler = Http2WriteScheduler(DataReceiptWriter(10, { _ => throw cause }))
            let stream = dataReceiptStream(scheduler)
            let pump = spawnScoped { scheduler.run() }
            try {
                let actual = @AssertThrows[IllegalStateException](stream.output().write(ByteView("abc"), options: IOOptions()))
                @Expect(refEq(actual, cause))
            } finally { scheduler.close(); let _ = pump.await() }
        }.await()
    }
}
