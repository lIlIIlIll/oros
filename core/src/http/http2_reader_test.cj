/* Adapted from Wirestack src/internal/http2/reader_loop_test.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0). The reader borrows
 * its source; physical abort belongs to the connection, not this loop. */
package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.http.h2.{Http2ConnectionCompletion, Http2ConnectionReceiveResult, Http2ConnectionRole,
    Http2ConnectionStateMachine, Http2Flags, Http2Frame, Http2FrameHeader, Http2FrameType,
    Http2Limits, Http2StreamId, Http2StreamTerminationListener, Http2StreamTerminationRegistry, encodeHttp2Settings,
    http2ClientPreface, http2ErrorCodeToWire, http2FrameTypeCode, serializeHttp2Frame}
@When[test]
import oros.io.{DirectBytesReader, DirectReader, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ReaderEvents <: Http2InboundFrameHandler & Http2StreamTerminationListener {
    let codes = ByteBuffer()
    var block = Array<Byte>()
    var terminals = 0
    var notifications = 0
    var goAway = false
    var rejectFrame = false

    public func handleFrame(frame: Http2Frame, result: Http2ConnectionReceiveResult): Unit {
        codes.append(ByteView([http2FrameTypeCode(frame.header.frameType)]))
        if (let Some(head) <- result.headerBlock) { block = head.bytes }
        if (rejectFrame) { throw IllegalStateException("frame rejected by handler") }
    }

    public func readerTerminated(_: Http2ConnectionCompletion, terminal: ?Http2Frame): Unit {
        terminals++
        goAway = terminal.isSome()
    }

    public func streamTerminated(_: Http2ConnectionCompletion): Unit { notifications++ }
}

@When[test]
private class InvalidReaderCount <: DirectReader {
    public prop clock: Clock { get() { SystemClock() } }
    public func read(target: Array<Byte>, options!: IOOptions): Int64 { target.size + 1 }
}

@When[test]
@Test
class Http2ConnectionReaderTest {
    private func settings(): Array<Byte> { serializeHttp2Frame(encodeHttp2Settings([])) }

    private func input(pieces: Array<Array<Byte>>): DirectReader {
        let buffer = ByteBuffer()
        for (piece in pieces) { buffer.append(ByteView(piece)) }
        DirectBytesReader(buffer.view())
    }

    @TestCase
    func oneReaderDecodesEveryByteBoundaryAndDispatchesInWireOrder(): Unit {
        let machine = Http2ConnectionStateMachine(Http2ConnectionRole.Client)
        let _ = machine.start()
        let events = ReaderEvents()
        let registry = Http2StreamTerminationRegistry(1u32)
        let _ = registry.register(events)
        let id = Http2StreamId(1u32)
        let first = Http2Frame(Http2FrameHeader(1u32, Http2FrameType.Headers, Http2Flags(raw: 0u8), id), [0x82u8])
        let last = Http2Frame(Http2FrameHeader(1u32, Http2FrameType.Continuation, Http2Flags(raw: 4u8), id), [0x84u8])
        let source = input([settings(), serializeHttp2Frame(first), serializeHttp2Frame(last)])
        let reader = Http2ConnectionReader(source, machine, events, registry, readSize: 1)
        @Expect(http2ErrorCodeToWire(reader.run(options: IOOptions()).code), 0u32)
        @Expect(events.codes.toArray(), [4u8, 1u8, 9u8])
        @Expect(events.block, [0x82u8, 0x84u8])
        @Expect(events.terminals == 1 && events.notifications == 1 && !reader.isRunning)
    }

    @TestCase
    func serverConsumesMagicAndFirstFrameFromTheSameRead(): Unit {
        let machine = Http2ConnectionStateMachine(Http2ConnectionRole.Server)
        let _ = machine.start()
        let events = ReaderEvents()
        let reader = Http2ConnectionReader(input([http2ClientPreface(), settings()]), machine, events,
            Http2StreamTerminationRegistry(1u32))
        @Expect(http2ErrorCodeToWire(reader.run(options: IOOptions()).code), 0u32)
        @Expect(events.codes.toArray(), [4u8])
        @Expect(machine.peerPrefaceComplete && machine.completionCount == 1)
    }

    @TestCase
    func eofDuringPrefaceOrFrameFailsAndWakesEveryStream(): Unit {
        for ((role, prefix) in [(Http2ConnectionRole.Server, "PRI".toArray()),
            (Http2ConnectionRole.Client, [0u8, 0u8, 8u8, 6u8])]) {
            let machine = Http2ConnectionStateMachine(role)
            let _ = machine.start()
            let events = ReaderEvents()
            let registry = Http2StreamTerminationRegistry(100u32)
            let listeners = Array<ReaderEvents>(100, { _ => ReaderEvents() })
            for (listener in listeners) { let _ = registry.register(listener) }
            let reader = Http2ConnectionReader(input([prefix]), machine, events, registry)
            @Expect(http2ErrorCodeToWire(reader.run(options: IOOptions()).code), 1u32)
            @Expect(events.goAway && events.terminals == 1 && registry.activeCount == 0)
            for (listener in listeners) { @Expect(listener.notifications, 1) }
        }
    }

    @TestCase
    func invalidTransportProgressAndHandlerFailureBecomeTerminal(): Unit {
        for (invalid in [false, true]) {
            let machine = Http2ConnectionStateMachine(Http2ConnectionRole.Client)
            let _ = machine.start()
            let events = ReaderEvents()
            events.rejectFrame = !invalid
            let source: DirectReader = if (invalid) { InvalidReaderCount() } else { input([settings(), settings()]) }
            let reader = Http2ConnectionReader(source, machine, events, Http2StreamTerminationRegistry(1u32))
            @Expect(http2ErrorCodeToWire(reader.run(options: IOOptions()).code), 2u32)
            @Expect(events.codes.toArray(), if (invalid) { Array<Byte>() } else { [4u8] })
            @Expect(events.terminals, 1)
        }
    }

    @TestCase
    func readerNotifiesTheReservedListenerBeyondTheStreamLimit(): Unit {
        let limits = Http2Limits(maxConcurrentStreams: 1u32)
        let registry = Http2StreamTerminationRegistry(limits.maxConcurrentStreams, reservedListeners: 1u32)
        let machine = Http2ConnectionStateMachine(Http2ConnectionRole.Client)
        let _ = machine.start()
        let events = ReaderEvents()
        let reader = Http2ConnectionReader(input([]), machine, events, registry, limits: limits)
        let stream = ReaderEvents()
        let reserved = ReaderEvents()
        let first = registry.register(stream)
        let second = registry.register(reserved)
        @Expect(registry.activeCount, 2)
        let _ = @AssertThrows[IllegalStateException](registry.register(ReaderEvents()))
        let _ = reader.run(options: IOOptions())
        first.unregister()
        second.unregister()
        @Expect(registry.activeCount == 0 && stream.notifications == 1 && reserved.notifications == 1)
        @Expect(events.terminals, 1)
    }

    @TestCase
    func readerLoopCanOnlyBeClaimedOnce(): Unit {
        let machine = Http2ConnectionStateMachine(Http2ConnectionRole.Client)
        let _ = machine.start()
        let events = ReaderEvents()
        let reader = Http2ConnectionReader(input([settings()]), machine, events, Http2StreamTerminationRegistry(1u32))
        @Assert(http2ErrorCodeToWire(reader.run(options: IOOptions()).code), 0u32)
        let _ = @AssertThrows[IllegalStateException](reader.run(options: IOOptions()))
        @Expect(machine.completionCount == 1 && events.terminals == 1)
    }
}
