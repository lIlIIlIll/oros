package oros.http

@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*
@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.http.h2.{Http2FrameParser, Http2Limits, encodeHttp2Ping, http2FrameTypeCode, http2SettingsAck}
@When[test]
import oros.io.{DirectMemoryStream, DirectWriter, IOOptions}
@When[test]
import oros.time.Clock

@When[test]
@Test
func queuedSettingsAckLeavesTheOnlyOrdinarySlotForTheFirstBatch(): Unit {
    let wire = DirectMemoryStream()
    let writer = Http2WriteScheduler(wire, limits: Http2ConnectionLimits(maxPendingWrites: 1u32))
    let ping = encodeHttp2Ping(Array<Byte>(8, repeat: b'p'))
    // No writer task yet: the ACK cannot leave the queue before admission.
    let _ = writer.enqueuePeerAck(http2SettingsAck()).getOrThrow()
    let _ = writer.enqueueControlBatch([ping])
    let _ = @AssertThrows[Http2WriteQueueFullException](writer.enqueue(ping))
    writer.close()
    let _ = spawnScoped { writer.run() }.await()
    let frames = Http2FrameParser().feed(wire.takeBytes())
    @Assert(frames.size, 2)
    @Expect(http2FrameTypeCode(frames[0].header.frameType) == 4u8 && frames[0].header.flags.isAck())
    @Expect(http2FrameTypeCode(frames[1].header.frameType), 6u8)
}

@When[test]
@Test
func oneSettingsAckReserveRemainsChargedUntilItsPartialWriteSettles(): Unit {
    let wire = PausedSettingsAck()
    let budget = Http2OutboundLedger(Http2OutboundLimits(ordinaryControlBytes: 17u64))
    let writer = Http2WriteScheduler(wire, Http2Limits(), Http2ConnectionLimits(maxPendingWrites: 1u32),
        None, wire.clock, Some(budget))
    let draft = writer.prepareHeaderBatch([encodeHttp2Ping(Array<Byte>(8, repeat: b'p'))])
    let first = writer.enqueuePeerAck(http2SettingsAck()).getOrThrow()
    let task = spawnScoped { writer.run() }
    try {
        wire.awaitSuffix()
        let _ = @AssertThrows[Http2WriteQueueFullException](writer.enqueuePeerAck(http2SettingsAck()).getOrThrow())
        wire.resume()
        if (let Http2WriteState.Written <- first.wait()) { () }
        else { throw IllegalStateException("original SETTINGS ACK did not retire successfully") }
        let second = writer.enqueuePeerAck(http2SettingsAck()).getOrThrow()
        if (let Http2WriteState.Written <- second.wait()) { () }
        else { throw IllegalStateException("reserved SETTINGS ACK slot was not reusable") }
    } finally {
        wire.resume()
        writer.discardHeaderBatch(draft)
        writer.close()
        let _ = task.await()
    }
    let frames = Http2FrameParser().feed(wire.capture.takeBytes())
    @Expect(frames.size, 2)
    for (frame in frames) {
        @Expect(http2FrameTypeCode(frame.header.frameType) == 4u8 && frame.header.flags.isAck())
    }
}

@When[test]
private class PausedSettingsAck <: DirectWriter {
    let capture = DirectMemoryStream()
    private let gate = Monitor()
    private var prefix = true
    private var holding = false
    private var resumed = false

    public prop clock: Clock { get() { capture.clock } }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        if (prefix) {
            prefix = false
            return capture.write(source.slice(0, 1), options: options)
        }
        synchronized(gate) {
            holding = true
            gate.notifyAll()
            while (!resumed) { gate.wait() }
        }
        capture.write(source, options: options)
    }

    func awaitSuffix(): Unit { synchronized(gate) { while (!holding) { gate.wait() } } }
    func resume(): Unit { synchronized(gate) { resumed = true; gate.notifyAll() } }
}
