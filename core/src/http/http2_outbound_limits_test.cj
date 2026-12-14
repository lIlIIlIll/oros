package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.http.h2.{HpackDecoder, HpackEncoder, HpackFieldEncoding, HpackHeaderField, Http2ErrorCode, Http2Flags,
    Http2FlowController, Http2Frame, Http2FrameHeader, Http2FrameParser, Http2FrameType, Http2GoAway, Http2Limits,
    Http2StreamId, decodeHttp2GoAway, decodeHttp2RstStream, encodeHttp2GoAway, encodeHttp2Ping, encodeHttp2RstStream,
    http2ErrorCodeToWire}
@When[test]
import oros.io.{DirectMemoryStream, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class SplitOutboundWire <: DirectWriter {
    private let time = SystemClock()
    private let gate = Monitor()
    private var first = true
    private var entered = false
    private var allowed = false
    var completeSuffix: Array<Byte> = []

    public prop clock: Clock { get() { time } }
    public func write(source: ByteView, options!: IOOptions): Int64 {
        synchronized(gate) {
            if (first) { first = false; return 10 }
            entered = true
            gate.notifyAll()
            while (!allowed) { gate.wait() }
            completeSuffix = source.toArray()
        }
        source.size
    }

    func awaitPartialWrite(): Unit { synchronized(gate) { while (!entered) { gate.wait() } } }
    func release(): Unit { synchronized(gate) { allowed = true; gate.notifyAll() } }
}

@When[test]
private func budgetWriter(transport: DirectWriter, ledger: Http2OutboundLedger): Http2WriteScheduler {
    let local = Http2ConnectionLimits(maxConcurrentStreams: 1u32, maxConcurrentPushes: 0u32, maxPushesPerRequest: 0u32)
    Http2WriteScheduler(transport, Http2Limits(), local, None, transport.clock, Some(ledger))
}

@When[test]
private func byteWrite(writer: Http2WriteScheduler, flow: Http2FlowController, owner: Http2OutboundOwner,
    id: Http2StreamId, payload: ByteView): Http2WriteTicket {
    let permit = flow.tryReserveSend(id, payload.size).getOrThrow()
    writer.enqueueDataChecked(payload, permit, { => () }, owner: Some(owner))
}

@When[test]
@Test
func aggregateDataStaysChargedWhileAnOriginalWriterHasAnUnsettledPrefix(): Unit {
    spawnScoped {
        let ledger = Http2OutboundLedger(Http2OutboundLimits(dataBytes: 12u64, dataBytesPerOwner: 12u64))
        let blocked = SplitOutboundWire(); let old = budgetWriter(blocked, ledger)
        let independentWire = DirectMemoryStream(); let next = budgetWriter(independentWire, ledger)
        let one = Http2StreamId(1u32); let oldFlow = Http2FlowController(); let nextFlow = Http2FlowController()
        oldFlow.openStream(one); nextFlow.openStream(one)
        let first = Http2OutboundOwner("left.test", 80, false)
        let second = Http2OutboundOwner("right.test", 80, false)
        let active = byteWrite(old, oldFlow, first, one, ByteView("abc"))
        let pump = spawnScoped { old.run() }
        try {
            blocked.awaitPartialWrite()
            old.abort()
            let _ = @AssertThrows[Http2WriteQueueFullException](byteWrite(next, nextFlow, second, one, ByteView("X")))
            @Expect(next.pendingWrites, 0)
            @Expect(nextFlow.pendingPermitCount, 0)
            @Expect(nextFlow.sendConnectionAvailable, 65535)
        } finally { blocked.release(); let _ = pump.await() }
        let retired = @AssertThrows[IOException](active.awaitData(3, IOOptions()))
        @Expect(retired.transferred, 3)
        @Expect(blocked.completeSuffix, [b'b', b'c'])
        let accepted = byteWrite(next, nextFlow, second, one, ByteView("xyz"))
        next.close(); let _ = next.run()
        @Expect(accepted.awaitData(3, IOOptions()), Some(3))
        let frames = Http2FrameParser().feed(independentWire.takeBytes())
        @Expect(frames.size, 1)
        @Expect(frames[0].payload, [b'x', b'y', b'z'])
    }.await()
}

@When[test]
@Test
func aggregateAuthorityLimitsShareCapacityWithoutChargingOrdinaryControlToData(): Unit {
    let ledger = Http2OutboundLedger(Http2OutboundLimits(dataBytes: 30u64, ordinaryControlBytes: 17u64,
        dataBytesPerOwner: 10u64, maximumOwners: 2))
    let left = budgetWriter(DirectMemoryStream(), ledger)
    let right = budgetWriter(DirectMemoryStream(), ledger)
    let one = Http2StreamId(1u32); let a = Http2FlowController(); let b = Http2FlowController()
    a.openStream(one); b.openStream(one)
    let authority = Http2OutboundOwner("origin.test", 443, true)
    let other = Http2OutboundOwner("other.test", 443, true)
    let charged = byteWrite(left, a, authority, one, ByteView("a"))
    let control = left.enqueue(encodeHttp2Ping(Array<Byte>(8, repeat: b'p')))
    let _ = @AssertThrows[Http2WriteQueueFullException](byteWrite(right, b, authority, one, ByteView("b")))
    @Expect(b.pendingPermitCount, 0)
    let third = Http2OutboundOwner("later.test", 443, true)
    let distinct = byteWrite(right, b, other, one, ByteView("c"))
    let _ = @AssertThrows[Http2WriteQueueFullException](byteWrite(right, b, third, one, ByteView("e")))
    @Expect(b.pendingPermitCount, 1)
    @Expect(distinct.cancel())
    let admittedLater = byteWrite(right, b, third, one, ByteView("f"))
    @Expect(admittedLater.cancel())
    @Expect(charged.cancel())
    let same = byteWrite(right, b, authority, one, ByteView("d"))
    @Expect(same.cancel())
    @Expect(control.cancel())
    @Expect(a.sendConnectionAvailable, 65535)
    @Expect(b.sendConnectionAvailable, 65535)
}

@When[test]
@Test
func ordinaryControlExhaustionDoesNotConsumeTheOtherWritersBoundedRetirementSlots(): Unit {
    let ledger = Http2OutboundLedger(Http2OutboundLimits(dataBytes: 12u64, ordinaryControlBytes: 29u64,
        dataBytesPerOwner: 12u64))
    let first = budgetWriter(DirectMemoryStream(), ledger)
    let secondWire = DirectMemoryStream(); let second = budgetWriter(secondWire, ledger)
    let opaque = Array<Byte>(8, repeat: b'p')
    let ping = first.enqueue(encodeHttp2Ping(opaque))
    let _ = @AssertThrows[Http2WriteQueueFullException](second.enqueue(encodeHttp2Ping(opaque)))
    @Expect(second.pendingWrites, 0)
    let id = Http2StreamId(1u32)
    let encoder = HpackEncoder()
    let fields = [HpackFieldEncoding(HpackHeaderField("x", "yes"))]
    let publish = { block: Array<Byte> => second.enqueueTransactionalHeaderBatch(outboundHeaderBatch(id, block)) }
    let _ = @AssertThrows[Http2WriteQueueFullException](encoder.encodeAndPublish(fields, publish))
    let graceful = second.enqueueLocalGoAway(encodeHttp2GoAway(Http2GoAway(id, Http2ErrorCode.NoError, [])))
    let failure = encodeHttp2GoAway(Http2GoAway(id, Http2ErrorCode.ProtocolError, []))
    let fatal = second.enqueueLocalGoAway(failure, terminal: true)
    @Expect(graceful.getOrThrow().id != fatal.getOrThrow().id)
    @Expect(second.enqueueLocalGoAway(failure, terminal: true).getOrThrow().id, fatal.getOrThrow().id)
    // Both GOAWAYs are already retained; neither takes a stream cleanup slot.
    for (_ in 0..4) { let _ = second.enqueueStreamControl(encodeHttp2RstStream(id, Http2ErrorCode.Cancel)) }
    let _ = @AssertThrows[Http2WriteQueueFullException](second.enqueueStreamControl(
        encodeHttp2RstStream(id, Http2ErrorCode.Cancel)))
    @Expect(second.pendingWrites, 6)
    @Expect(ping.cancel())
    let _ = encoder.encodeAndPublish(fields, publish)
    second.close(); let _ = second.run()
    let frames = Http2FrameParser().feed(secondWire.takeBytes())
    @Expect(frames.size, 8)
    @Expect(http2ErrorCodeToWire(decodeHttp2GoAway(frames[0]).errorCode), 0u32)
    @Expect(http2ErrorCodeToWire(decodeHttp2GoAway(frames[1]).errorCode), 1u32)
    for (index in 2..6) { @Expect(http2ErrorCodeToWire(decodeHttp2RstStream(frames[index])), 8u32) }
    let block = ByteBuffer()
    block.append(ByteView(frames[6].payload))
    block.append(ByteView(frames[7].payload))
    let decoded = HpackDecoder().decode(block.takeArray())
    @Expect(decoded.size, 1)
    @Expect(decoded[0].name, "x")
    @Expect(decoded[0].value, "yes")
    let reusable = first.enqueue(encodeHttp2Ping(opaque))
    @Expect(reusable.cancel())
}

@When[test]
private func outboundHeaderBatch(id: Http2StreamId, block: Array<Byte>): Array<Http2Frame> {
    [Http2Frame(Http2FrameHeader(1u32, Http2FrameType.Headers, Http2Flags(), id), block.slice(0, 1)),
        Http2Frame(Http2FrameHeader(UInt32(block.size - 1), Http2FrameType.Continuation, Http2Flags(raw: 4u8), id),
            block.slice(1, block.size - 1))]
}

@When[test]
@Test
func writeCutoffRejectsStagedHeadersWithoutPublishingQueueOrHpackState(): Unit {
    for (deliverWake in [false, true]) { verifyUnpublishedHeadersAtCutoff(deliverWake) }
}

@When[test]
private func verifyUnpublishedHeadersAtCutoff(deliverWake: Bool): Unit {
    let clock = ManualClock()
    let wire = DirectMemoryStream()
    let ledger = Http2OutboundLedger(Http2OutboundLimits(ordinaryControlBytes: 32u64))
    let limits = Http2ConnectionLimits(maxConcurrentStreams: 1u32, maxConcurrentPushes: 0u32, maxPushesPerRequest: 0u32)
    let writer = Http2WriteScheduler(wire, Http2Limits(), limits, None, clock, Some(ledger))
    let encoder = HpackEncoder()
    let id = Http2StreamId(1u32)
    let cutoff = Http2WriteCutoff(IOOptions().withTimeout(Duration.second, clock))
    let fields = [HpackFieldEncoding(HpackHeaderField("x", "yes"))]
    let failure = @AssertThrows[IOException](encoder.encodeAndPublish(fields, { block =>
        let batch = writer.prepareHeaderBatch(outboundHeaderBatch(id, block))
        try {
            if (deliverWake) { cutoff.expire() } else { clock.advance(Duration.second); cutoff.sample(clock) }
            writer.publishHeaderBatch(batch, cutoff: Some(cutoff))
        } finally { writer.discardHeaderBatch(batch) }
    }))
    @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
    @Expect(writer.pendingWrites, 0)
    let _ = encoder.encodeAndPublish(fields,
        { block => writer.enqueueTransactionalHeaderBatch(outboundHeaderBatch(id, block)) })
    writer.close()
    let _ = writer.run()
    let frames = Http2FrameParser().feed(wire.takeBytes())
    @Expect(frames.size, 2)
    let block = ByteBuffer()
    for (frame in frames) { block.append(ByteView(frame.payload)) }
    let decoded = HpackDecoder().decode(block.takeArray())
    @Expect(decoded.size, 1)
    @Expect(decoded[0].name == "x" && decoded[0].value == "yes")
}


@When[test]
@Test
func originalStopPublishedAfterHeaderSamplingStillRejectsThePrivateBatch(): Unit {
    let clock = ManualClock()
    let wire = DirectMemoryStream()
    let writer = budgetWriter(wire, Http2OutboundLedger(Http2OutboundLimits(ordinaryControlBytes: 32u64)))
    let encoder = HpackEncoder()
    let id = Http2StreamId(1u32)
    let fields = [HpackFieldEncoding(HpackHeaderField("x", "accepted"))]
    let original = CancellationSource()
    let effective = CancellationSource()
    let options = IOOptions(token: effective.token)
    let cutoff = Http2WriteCutoff(options.withTimeout(Duration.second, clock), caller: original.token)
    let failure = @AssertThrows[IOException](encoder.encodeAndPublish(fields, { block =>
        let batch = writer.prepareHeaderBatch(outboundHeaderBatch(id, block))
        try {
            cutoff.sample(clock)
            original.cancel()
            writer.publishHeaderBatch(batch, cutoff: Some(cutoff))
        } finally { writer.discardHeaderBatch(batch) }
    }))
    @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
    @Expect(!effective.token.isCancellationRequested)
    let stop = Http2HeadCancellation(options.token, original.token)
    let refused = @AssertThrows[IOException](encoder.encodeAndPublish(fields,
        { block => writer.enqueueTransactionalHeaderBatch(outboundHeaderBatch(id, block), cancellation: Some(stop)) }))
    @Expect(refused.kind == IOErrorKind.Cancelled && refused.transferred == 0)
    let _ = encoder.encodeAndPublish(fields,
        { block => writer.enqueueTransactionalHeaderBatch(outboundHeaderBatch(id, block)) })
    writer.close()
    let _ = writer.run()
    let frames = Http2FrameParser().feed(wire.takeBytes())
    @Expect(frames.size, 2)
    let block = ByteBuffer()
    for (frame in frames) { block.append(ByteView(frame.payload)) }
    @Expect(HpackDecoder().decode(block.takeArray())[0].value, "accepted")
}