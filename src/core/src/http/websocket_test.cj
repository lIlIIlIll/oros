/*
 * WebSocket framing, handshake and upgrade regression tests.
 *
 * Adapted from Wirestack `src/http/websocket_test.cj` and
 * `src/http/websocket_handshake_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros: the transport is a scripted `DirectReader` plus a
 * recording `DirectWriter` and a recording terminal — the same fixture shape
 * `connection_test.cj` uses — instead of Wirestack's `MemoryTransport`, so no
 * task scope, socket or TLS provider participates. Crypto is injected
 * (`WebSocketCrypto`) rather than reached through the TLS engine, and
 * `OperationContext` became `IOOptions`.
 *
 * Cases that need HTTP/2 extended CONNECT or per-stage network accounting are
 * listed as unmapped in docs/oros/wirestack-http1.md rather than rewritten.
 */

package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{DirectBytesReader, DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.collection.ArrayList
@When[test]
import std.unittest.*
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.testmacro.*

/* Deterministic provider: a fixed nonce and a fixed accept digest. */
@When[test]
private class WsFixedCrypto <: WebSocketCrypto {
    private let keyBytes: Array<Byte>
    private let accept: String

    init(keyBytes!: Array<Byte> = Array<Byte>(16, repeat: 0x2au8), accept!: String = "fixed") {
        this.keyBytes = keyBytes.clone()
        this.accept = accept
    }

    public func randomBytes(size: Int64): Array<Byte> {
        if (size != keyBytes.size) { throw IllegalStateException("unexpected random request") }
        keyBytes.clone()
    }

    public func sha1Base64(input: Array<Byte>): String { accept }
}

/* A provider that fails, to prove there is no silent fallback. */
@When[test]
private class WsFailingCrypto <: WebSocketCrypto {
    public func randomBytes(size: Int64): Array<Byte> {
        throw IllegalStateException("no entropy")
    }

    public func sha1Base64(input: Array<Byte>): String {
        throw IllegalStateException("no digest")
    }
}

/* Inbound wire bytes for one session, delivered at most `perRead` at a time. */
@When[test]
private class WsScriptedReader <: DirectReader {
    private let storage = ByteBuffer()
    private let perRead: Int64
    private var consumed = 0
    var beforeRead: () -> Unit = { => () }
    var beforeReadWithOptions: (IOOptions) -> Unit = { _ => () }

    private let clockSource: Clock
    public prop clock: Clock { get() { clockSource } }

    init(perRead!: Int64 = 0, clock!: Clock = SystemClock()) {
        this.perRead = perRead
        clockSource = clock
    }

    func feed(bytes: Array<Byte>): Unit { storage.append(ByteView(bytes)) }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (destination.size == 0) { return 0 }
        beforeRead()
        beforeReadWithOptions(options)
        let view = storage.view()
        if (consumed >= view.size) { return 0 }
        var want = min(destination.size, view.size - consumed)
        if (perRead > 0 && want > perRead) { want = perRead }
        for (index in 0..want) { destination[index] = view[consumed + index] }
        consumed += want
        want
    }
}

/* Outbound bytes of one session. */
@When[test]
private class WsRecordingWriter <: DirectWriter {
    private let storage = ByteBuffer()
    var beforeWriteWithOptions: (IOOptions) -> Unit = { _ => () }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        beforeWriteWithOptions(options)
        storage.append(source)
        source.size
    }

    func bytes(): Array<Byte> { storage.toArray() }
}

/* Terminal events, so "closed once" versus "aborted" is observable. */
@When[test]
private class WsTerminal <: DirectResource {
    var closeCalls = 0
    var abortCalls = 0
    var onClose: (IOOptions) -> Unit = { _ => () }
    var onAbort: () -> Unit = { => () }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func close(options!: IOOptions = IOOptions()): Unit { closeCalls++; onClose(options) }

    public func abort(): Unit { abortCalls++; onAbort() }

    public func isClosed(): Bool { closeCalls + abortCalls > 0 }
}

/* One scripted duplex plus its observable ends. */
@When[test]
private class WsWire {
    let reader: WsScriptedReader
    let writer = WsRecordingWriter()
    let terminal = WsTerminal()

    init(perRead!: Int64 = 0, clock!: Clock = SystemClock()) {
        reader = WsScriptedReader(perRead: perRead, clock: clock)
    }

    func feed(bytes: Array<Byte>): Unit { reader.feed(bytes) }

    func duplex(): HttpDuplex { HttpDuplex(reader, writer, terminal) }

    func outbound(): Array<Byte> { writer.bytes() }
}

@When[test]
private class WsCloseLatch {
    private let gate = Monitor()
    private var opened = false
    func open(): Unit { synchronized(gate) { opened = true; gate.notifyAll() } }
    func wait(): Unit {
        let clock = SystemClock()
        let until = clock.now() + 4 * Duration.second
        synchronized(gate) {
            while (!opened) {
                let left = until - clock.now()
                if (left <= Duration.Zero) { throw IllegalStateException("WebSocket close test lost its boundary") }
                let _ = gate.wait(timeout: left)
            }
        }
    }
    func isOpen(): Bool { synchronized(gate) { opened } }
}

@When[test]
private class WsJoinClock <: Clock {
    private let system = SystemClock()
    private let gate = Monitor()
    private var pending: Option<() -> Unit> = None
    private let holdRegistration: Bool
    private var phase = 0
    private var follower: ?Thread = None
    private var samples = 0
    let enteringReceive = WsCloseLatch()
    let releaseReceive = WsCloseLatch()
    let checked = Array<WsCloseLatch>(3, { _ => WsCloseLatch() })
    let registering = WsCloseLatch()
    let releaseRegistration = WsCloseLatch()
    init(holdRegistration: Bool) { this.holdRegistration = holdRegistration }

    public func now(): MonotonicInstant {
        let pause = synchronized(gate) {
            if (pending.isSome()) { checked[phase].open() }
            if (let Some(thread) <- follower && thread.id == Thread.currentThread.id) {
                // The first sample computes the close bound; the second checks
                // the receive deadline outside the session's admission lock.
                samples++
                samples == 2
            } else { false }
        }
        if (pause) { enteringReceive.open(); releaseReceive.wait() }
        system.now()
    }
    public func scheduleWake(at: MonotonicInstant, action: () -> Unit): WakeToken {
        registering.open()
        if (holdRegistration) { releaseRegistration.wait() }
        synchronized(gate) { pending = Some(action) }
        system.scheduleWake(at, action)
    }
    func wakeWaitingCaller(next: Int64): Unit {
        let notify = synchronized(gate) { phase = next; pending.getOrThrow() }
        notify()
        checked[next].wait()
    }
    func parkBeforeReceive(): Unit { synchronized(gate) { follower = Some(Thread.currentThread) } }
}

@When[test]
private func wsMaskedFrame(opcode: Byte, finalFragment: Bool,
    payload: Array<Byte>): Array<Byte> {
    let mask = [1u8, 2u8, 3u8, 4u8]
    let output = Array<Byte>(2 + mask.size + payload.size, repeat: 0u8)
    output[0] = (if (finalFragment) { 0x80u8 } else { 0u8 }) | opcode
    output[1] = 0x80u8 | UInt8(payload.size)
    for (index in 0..mask.size) { output[2 + index] = mask[index] }
    for (index in 0..payload.size) {
        output[2 + mask.size + index] = payload[index] ^ mask[index % mask.size]
    }
    output
}

/* A server-to-client frame: unmasked, as RFC 6455 requires in that direction. */
@When[test]
private func wsPlainFrame(opcode: Byte, finalFragment: Bool,
    payload: Array<Byte>): Array<Byte> {
    let output = Array<Byte>(2 + payload.size, repeat: 0u8)
    output[0] = (if (finalFragment) { 0x80u8 } else { 0u8 }) | opcode
    output[1] = UInt8(payload.size)
    for (index in 0..payload.size) { output[2 + index] = payload[index] }
    output
}

@When[test]
@Test
class WebSocketFramingTest {
    @TestCase
    func serverDecodesMaskedFramesAndPongAnswersPing(): Unit {
        let wire = WsWire()
        wire.feed(wsMaskedFrame(0x01u8, true, "hello".toArray()))
        wire.feed(wsMaskedFrame(0x09u8, true, "probe".toArray()))
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Server, None)
        try {
            let frame = session.receive()
            @Expect(frame.opcode, WebSocketOpcode.Text)
            @Expect(frame.finalFragment)
            @Expect(frame.payload, "hello".toArray())

            let ping = session.receive()
            @Expect(ping.opcode, WebSocketOpcode.Ping)
            @Expect(ping.payload, "probe".toArray())
            /* The automatic Pong is unmasked by a server and carries the payload. */
            @Expect(wire.outbound(), [0x8au8, 0x05u8, b'p', b'r', b'o', b'b', b'e'])
        } finally {
            session.close(options: IOOptions())
        }
        @Expect(wire.terminal.abortCalls, 1)
        @Expect(wire.terminal.closeCalls, 0)
    }

    @TestCase
    func clientMasksOutboundFramesWithProviderBytes(): Unit {
        let wire = WsWire()
        let crypto = WsFixedCrypto(keyBytes: [1u8, 2u8, 3u8, 4u8])
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Client, Some(crypto))
        try {
            session.send(WebSocketFrame(WebSocketOpcode.Binary, payload: [0x10u8, 0x20u8]))
            @Expect(wire.outbound(),
                [0x82u8, 0x82u8, 1u8, 2u8, 3u8, 4u8, 0x10u8 ^ 1u8, 0x20u8 ^ 2u8])
        } finally {
            session.close(options: IOOptions())
        }
    }

    @TestCase
    func fragmentsAndUtf8AreValidatedAcrossFrameBoundaries(): Unit {
        let wire = WsWire(perRead: 1)
        wire.feed(wsMaskedFrame(0x01u8, false, [0xe4u8, 0xb8u8]))
        wire.feed(wsMaskedFrame(0x00u8, true, [0xadu8]))
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Server, None)
        try {
            let first = session.receive()
            @Expect(first.opcode, WebSocketOpcode.Text)
            @Expect(!first.finalFragment)
            let second = session.receive()
            @Expect(second.opcode, WebSocketOpcode.Continuation)
            @Expect(second.payload, [0xadu8])
        } finally {
            session.close(options: IOOptions())
        }
    }

    @TestCase
    func invalidUtf8AndUnmaskedClientFramesFailClosed(): Unit {
        let unmaskedWire = WsWire()
        unmaskedWire.feed([0x81u8, 0x01u8, b'x'])
        let unmaskedSession = WebSocketSession(unmaskedWire.duplex(), WebSocketRole.Server, None)
        try {
            let unmasked = @AssertThrows[WebSocketException](unmaskedSession.receive())
            @Expect(unmasked.code, WebSocketErrorCode.ProtocolViolation)
            @Expect(unmasked.closeCode, Some(1002u16))
        } finally {
            unmaskedSession.close(options: IOOptions())
        }

        let invalidWire = WsWire()
        invalidWire.feed(wsMaskedFrame(0x01u8, true, [0xffu8]))
        let invalidSession = WebSocketSession(invalidWire.duplex(), WebSocketRole.Server, None)
        try {
            let invalid = @AssertThrows[WebSocketException](invalidSession.receive())
            @Expect(invalid.code, WebSocketErrorCode.InvalidPayload)
            @Expect(invalid.closeCode, Some(1007u16))
        } finally {
            invalidSession.close(options: IOOptions())
        }
    }

    @TestCase
    func nonCanonicalLengthsAreRejectedBeforePayload(): Unit {
        let cases: Array<Array<Byte>> = [
            [0x81u8, 0xfeu8, 0x00u8, 0x01u8, 1u8, 2u8, 3u8, 4u8, b'x' ^ 1u8],
            [0x82u8, 0xffu8, 0x80u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8]
        ]
        for (wireBytes in cases) {
            let wire = WsWire()
            wire.feed(wireBytes)
            let session = WebSocketSession(wire.duplex(), WebSocketRole.Server, None)
            try {
                let error = @AssertThrows[WebSocketException](session.receive())
                @Expect(error.code, WebSocketErrorCode.ProtocolViolation)
                @Expect(error.closeCode, Some(1002u16))
            } finally {
                session.close(options: IOOptions())
            }
        }
    }

    @TestCase
    func frameAndMessageBoundsAreEnforcedBeforeWriting(): Unit {
        let limits = WebSocketLimits(maximumFrameBytes: 4, maximumMessageBytes: 4,
            ioBufferBytes: 1, closeTimeout: Duration.second)
        let wire = WsWire()
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Client,
            Some(WsFixedCrypto(keyBytes: [1u8, 2u8, 3u8, 4u8])), limits: limits)
        try {
            session.send(WebSocketFrame(WebSocketOpcode.Binary,
                payload: [1u8, 2u8, 3u8], finalFragment: false))
            let tooLarge = @AssertThrows[WebSocketException](session.send(
                WebSocketFrame(WebSocketOpcode.Continuation, payload: [4u8, 5u8])
            ))
            @Expect(tooLarge.code, WebSocketErrorCode.MessageTooLarge)
            @Expect(!session.isClosed())
            session.send(WebSocketFrame(WebSocketOpcode.Continuation, payload: [4u8]))
            let peer = WsWire(perRead: 1)
            peer.feed(wire.outbound())
            let server = WebSocketSession(peer.duplex(), WebSocketRole.Server, None, limits: limits)
            try {
                let first = server.receive()
                let end = server.receive()
                @Expect(first.opcode == WebSocketOpcode.Binary && !first.finalFragment)
                @Expect(first.payload, [1u8, 2u8, 3u8])
                @Expect(end.opcode == WebSocketOpcode.Continuation && end.finalFragment)
                @Expect(end.payload, [4u8])
            } finally { server.abort() }
        } finally {
            session.close(options: IOOptions())
        }
    }

    @TestCase
    func closeHandshakeCompletesBothOwners(): Unit {
        let wire = WsWire()
        wire.feed(wsPlainFrame(0x08u8, true, [0x03u8, 0xe8u8, b'o', b'k']))
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Client,
            Some(WsFixedCrypto(keyBytes: [1u8, 2u8, 3u8, 4u8])))
        try {
            let frame = session.receive()
            @Expect(frame.opcode, WebSocketOpcode.Close)
            @Expect(session.isClosed())
            /*
             * The reply echoes the received status and reason, and a client's
             * outbound frames are masked: [opcode+len][mask][masked payload].
             */
            @Expect(wire.outbound(),
                [0x88u8, 0x84u8, 1u8, 2u8, 3u8, 4u8,
                    0x03u8 ^ 1u8, 0xe8u8 ^ 2u8, b'o' ^ 3u8, b'k' ^ 4u8])
        } finally {
            session.close(options: IOOptions())
        }
        @Expect(wire.terminal.closeCalls, 1)
    }

    @TestCase
    func aPeerCloseCannotEraseTheParentDeadlineOrHideTransportTeardownFailure(): Unit {
        for (initiate in [true, false]) {
            let wire = WsWire()
            let session = WebSocketSession(wire.duplex(), WebSocketRole.Client,
                Some(WsFixedCrypto(keyBytes: [1u8, 2u8, 3u8, 4u8])))
            let stop = CancellationSource()
            let due = session.clock.now() + Duration.second
            let opts = IOOptions(token: stop.token, deadline: Some(due))
            let failure = IOException(IOErrorKind.BrokenPipe, 0)
            wire.terminal.onClose = { seen =>
                @Expect(seen.deadline, Some(due))
                stop.cancel()
                @Expect(seen.token.isCancellationRequested)
                throw failure
            }
            wire.feed(wsPlainFrame(0x08u8, true, [3u8,232u8]))
            let run = { => if (initiate) { session.closeHandshake(options: opts) } else { let _ = session.receive(options: opts) } }
            let rejected = @AssertThrows[WebSocketException](run())
            @Expect(rejected.code, WebSocketErrorCode.TransportFailure)
            @Expect(refEq(rejected.cause.getOrThrow(), failure))
            @Expect(wire.terminal.closeCalls, 1); @Expect(wire.terminal.abortCalls, 1)
        }
    }

    @TestCase
    func concurrentClosersJoinThePeerCloseOutcomeWithoutOwningItsRetirement(): Unit {
        for (mode in 0..5) {
            spawnScoped {
                let clock = WsJoinClock(mode == 3)
                let wire = WsWire(clock: clock)
                let session = WebSocketSession(wire.duplex(), WebSocketRole.Client,
                    Some(WsFixedCrypto(keyBytes: [1u8, 2u8, 3u8, 4u8])))
                let entered = WsCloseLatch()
                let releaseClose = WsCloseLatch()
                let aborting = WsCloseLatch()
                let releaseAbort = WsCloseLatch()
                let done = WsCloseLatch()
                let original = IOException(IOErrorKind.BrokenPipe, 0)
                let stop = CancellationSource()
                let ownerStop = CancellationSource()
                wire.feed(wsPlainFrame(0x08u8, true, [3u8,232u8]))
                wire.terminal.onClose = { options =>
                    entered.open(); releaseClose.wait()
                    if (mode == 1) { throw original }
                    if (mode == 4) { options.checkActive(clock) }
                }
                wire.terminal.onAbort = { =>
                    aborting.open(); releaseAbort.wait()
                    throw IOException(IOErrorKind.Closed, 0)
                }
                let invoke = { options: IOOptions =>
                    try { session.closeHandshake(options: options); None<WebSocketException> }
                    catch (error: WebSocketException) { Some(error) }
                }
                let owner = spawnScoped { invoke(IOOptions(token: ownerStop.token)) }
                try {
                    entered.wait()
                    let follower = spawnScoped {
                        try { invoke(IOOptions(token: stop.token)) }
                        finally { done.open(); clock.registering.open(); for (signal in clock.checked) { signal.open() } }
                    }
                    if (mode == 3) {
                        // Publish while notification registration is in progress.
                        clock.registering.wait()
                        @Assert(!done.isOpen())
                        releaseClose.open()
                        @Expect(owner.await().isNone())
                        clock.releaseRegistration.open()
                        @Expect(follower.await().isNone())
                    } else {
                        clock.checked[0].wait()
                        @Assert(!done.isOpen())
                        clock.wakeWaitingCaller(1)
                        @Expect(!done.isOpen())
                        if (mode == 2) {
                            stop.cancel()
                            @Expect(follower.await().getOrThrow().code, WebSocketErrorCode.ContextStopped)
                            @Expect(wire.terminal.abortCalls, 0)
                        }
                        if (mode == 4) { ownerStop.cancel() }
                        releaseClose.open()
                        if (mode == 1 || mode == 4) {
                            aborting.wait()
                            clock.wakeWaitingCaller(2)
                            @Expect(!done.isOpen())
                            releaseAbort.open()
                            let first = owner.await().getOrThrow()
                            let second = follower.await().getOrThrow()
                            @Expect(second.code, WebSocketErrorCode.TransportFailure)
                            @Expect(refEq(second, first))
                            if (mode == 1) { @Expect(refEq(second.cause.getOrThrow(), original)) }
                            else { @Expect((second.cause.getOrThrow() as IOException).getOrThrow().kind, IOErrorKind.Cancelled) }
                            @Expect(wire.terminal.abortCalls, 1)
                        } else {
                            @Expect(owner.await().isNone())
                            if (mode == 0) { @Expect(follower.await().isNone()) }
                        }
                    }
                    @Expect(wire.terminal.closeCalls, 1)
                    @Expect(wire.terminal.abortCalls, if (mode == 1 || mode == 4) { 1 } else { 0 })
                    @Expect(wire.outbound(), [0x88u8,0x82u8,1u8,2u8,3u8,4u8,2u8,234u8])
                } finally { releaseClose.open(); releaseAbort.open(); clock.releaseRegistration.open() }
            }.await()
        }
    }

    @TestCase
    func aReceiveRefusedAfterThePeerClaimsCloseJoinsTheSameFailure(): Unit {
        spawnScoped {
            let clock = WsJoinClock(false)
            let wire = WsWire(clock: clock)
            let session = WebSocketSession(wire.duplex(), WebSocketRole.Client,
                WsFixedCrypto(keyBytes: [1u8,2u8,3u8,4u8]))
            let reading = WsCloseLatch()
            let releaseRead = WsCloseLatch()
            let closing = WsCloseLatch()
            let releaseClose = WsCloseLatch()
            let followerDone = WsCloseLatch()
            let injected = IOException(IOErrorKind.BrokenPipe, 0)
            wire.feed(wsPlainFrame(0x08u8, true, [3u8,232u8]))
            wire.reader.beforeRead = { => reading.open(); releaseRead.wait() }
            wire.terminal.onClose = { _ => closing.open(); releaseClose.wait(); throw injected }
            let invoke = { =>
                try { session.closeHandshake(); None<WebSocketException> }
                catch (failure: WebSocketException) { Some(failure) }
            }
            let owner = spawnScoped { invoke() }
            try {
                reading.wait()
                let follower = spawnScoped {
                    clock.parkBeforeReceive()
                    try { invoke() }
                    finally { followerDone.open(); clock.enteringReceive.open(); clock.checked[0].open() }
                }
                clock.enteringReceive.wait()
                @Assert(!followerDone.isOpen())
                releaseRead.open()
                closing.wait()
                clock.releaseReceive.open()
                clock.checked[0].wait()
                @Expect(!followerDone.isOpen())
                releaseClose.open()
                let failure = follower.await().getOrThrow()
                @Expect(refEq(failure, owner.await().getOrThrow()))
                @Expect(refEq(failure.cause.getOrThrow(), injected))
                @Expect(wire.terminal.closeCalls, 1); @Expect(wire.terminal.abortCalls, 1)
            } finally { releaseRead.open(); clock.releaseReceive.open(); releaseClose.open() }
        }.await()
    }

    @TestCase
    func framePayloadIsOwnedAndCloseInputIsStrict(): Unit {
        let source = [1u8, 2u8]
        let frame = WebSocketFrame(WebSocketOpcode.Binary, payload: source)
        source[0] = 9u8
        let returned = frame.payload
        returned[1] = 8u8
        @Expect(frame.payload, [1u8, 2u8])
        @AssertThrows[IllegalArgumentException](
            WebSocketFrame(WebSocketOpcode.Close, payload: [0x03u8])
        )
        @AssertThrows[IllegalArgumentException](
            WebSocketFrame(WebSocketOpcode.Ping, payload: Array<Byte>(126, repeat: 0u8))
        )
    }

    @TestCase
    func cancelledOptionsPerformNoIoAndLeaveSessionHealthy(): Unit {
        let wire = WsWire()
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Server, WsFixedCrypto())
        let source = CancellationSource()
        source.cancel()
        try {
            let error = @AssertThrows[WebSocketException](session.send(
                WebSocketFrame(WebSocketOpcode.Binary, payload: [1u8]),
                options: IOOptions(token: source.token)
            ))
            @Expect(error.code, WebSocketErrorCode.ContextStopped)
            @Expect(!session.isClosed())
            @Expect(wire.outbound().size, 0)
            wire.feed(wsMaskedFrame(0x02u8, true, [2u8]))
            let received = session.receive()
            @Expect(received.payload, [2u8])
        } finally {
            session.close(options: IOOptions())
        }
    }

    @TestCase
    func cancellationDuringReadRetainsCallerStopAndAbortsOnce(): Unit {
        let wire = WsWire()
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Server, None<WebSocketCrypto>)
        let entered = WsCloseLatch()
        let releaseRead = WsCloseLatch()
        let stop = CancellationSource()
        wire.reader.beforeReadWithOptions = { _ =>
            entered.open()
            releaseRead.wait()
            throw IOException(IOErrorKind.Cancelled, 0)
        }
        let reading = spawnScoped {
            try {
                let _ = session.receive(options: IOOptions(token: stop.token))
                None<WebSocketException>
            } catch (error: WebSocketException) {
                Some(error)
            }
        }
        try {
            entered.wait()
            stop.cancel()
            releaseRead.open()
            let failure = reading.await().getOrThrow()
            @Expect(failure.code, WebSocketErrorCode.ContextStopped)
            @Expect((failure.cause.getOrThrow() as IOException).getOrThrow().kind, IOErrorKind.Cancelled)
            @Expect(session.isClosed())
            @Expect(wire.terminal.abortCalls, 1)
        } finally {
            releaseRead.open()
            session.close()
        }
        @Expect(wire.terminal.abortCalls, 1)
    }

    @TestCase
    func localCloseWinsCancellationDuringAnActiveRead(): Unit {
        let wire = WsWire()
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Server, None<WebSocketCrypto>)
        let entered = WsCloseLatch()
        let releaseRead = WsCloseLatch()
        let stop = CancellationSource()
        wire.reader.beforeReadWithOptions = { _ =>
            entered.open()
            releaseRead.wait()
            throw IOException(IOErrorKind.Cancelled, 0)
        }
        wire.terminal.onAbort = { =>
            stop.cancel()
            releaseRead.open()
        }
        let reading = spawnScoped {
            try {
                let _ = session.receive(options: IOOptions(token: stop.token))
                None<WebSocketException>
            } catch (error: WebSocketException) {
                Some(error)
            }
        }
        try {
            entered.wait()
            session.close()
            @Expect(reading.await().getOrThrow().code, WebSocketErrorCode.Closed)
            @Expect(stop.token.isCancellationRequested)
            @Expect(wire.terminal.abortCalls, 1)
        } finally {
            releaseRead.open()
            session.close()
        }
        @Expect(wire.terminal.abortCalls, 1)
    }

    @TestCase
    func localClosePreservesTheActiveWritersPartialFailure(): Unit {
        let wire = WsWire()
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Server, None<WebSocketCrypto>)
        let failure = IOException(IOErrorKind.BrokenPipe, 1, nativeStatus: 32)
        wire.writer.beforeWriteWithOptions = { _ =>
            session.close()
            throw failure
        }
        let error = @AssertThrows[WebSocketException](session.send(
            WebSocketFrame(WebSocketOpcode.Binary, payload: [1u8])))
        @Expect(error.code, WebSocketErrorCode.Closed)
        @Expect(refEq(error.cause.getOrThrow(), failure))
        @Expect(wire.terminal.abortCalls, 1)
    }

    @TestCase
    func cancelledReaderWaiterReleasesItsAdmissionSlot(): Unit {
        let clock = WsJoinClock(false)
        let wire = WsWire(clock: clock)
        wire.feed(wsMaskedFrame(0x02u8, true, [1u8]))
        let activeEntered = WsCloseLatch()
        let releaseActive = WsCloseLatch()
        let waiterFinished = WsCloseLatch()
        wire.reader.beforeReadWithOptions = { _ =>
            activeEntered.open()
            releaseActive.wait()
        }
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Server, None<WebSocketCrypto>)
        let active = spawnScoped { session.receive() }
        activeEntered.wait()
        let stop = CancellationSource()
        let options = IOOptions(token: stop.token, deadline: Some(clock.now() + 30 * Duration.second))
        let waiting = spawnScoped {
            try {
                let _ = session.receive(options: options)
                None<WebSocketException>
            } catch (error: WebSocketException) {
                Some(error)
            } finally {
                waiterFinished.open()
            }
        }
        try {
            clock.checked[0].wait()
            let overflow = @AssertThrows[WebSocketException](session.receive())
            @Expect(overflow.code, WebSocketErrorCode.CapacityExceeded)
            stop.cancel()
            waiterFinished.wait()
            @Expect(waiting.await().getOrThrow().code, WebSocketErrorCode.ContextStopped)
            @Expect(!session.isClosed())
            @Expect(wire.terminal.abortCalls, 0)
            releaseActive.open()
            @Expect(active.await().payload, [1u8])
            wire.feed(wsMaskedFrame(0x02u8, true, [2u8]))
            @Expect(session.receive().payload, [2u8])
        } finally {
            releaseActive.open()
            session.close()
        }
        @Expect(wire.terminal.abortCalls, 1)
    }

    @TestCase
    func cancelledWriterWaiterReleasesItsAdmissionSlot(): Unit {
        let clock = WsJoinClock(false)
        let wire = WsWire(clock: clock)
        let activeEntered = WsCloseLatch()
        let releaseActive = WsCloseLatch()
        let waiterFinished = WsCloseLatch()
        wire.writer.beforeWriteWithOptions = { _ =>
            activeEntered.open()
            releaseActive.wait()
        }
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Server, None<WebSocketCrypto>)
        let active = spawnScoped {
            session.send(WebSocketFrame(WebSocketOpcode.Binary, payload: [1u8]))
        }
        activeEntered.wait()
        let stop = CancellationSource()
        let options = IOOptions(token: stop.token, deadline: Some(clock.now() + 30 * Duration.second))
        let waiting = spawnScoped {
            try {
                session.send(WebSocketFrame(WebSocketOpcode.Binary, payload: [2u8]), options: options)
                None<WebSocketException>
            } catch (error: WebSocketException) {
                Some(error)
            } finally {
                waiterFinished.open()
            }
        }
        try {
            clock.checked[0].wait()
            let overflow = @AssertThrows[WebSocketException](session.send(
                WebSocketFrame(WebSocketOpcode.Binary, payload: [4u8])))
            @Expect(overflow.code, WebSocketErrorCode.CapacityExceeded)
            stop.cancel()
            waiterFinished.wait()
            @Expect(waiting.await().getOrThrow().code, WebSocketErrorCode.ContextStopped)
            @Expect(!session.isClosed())
            @Expect(wire.terminal.abortCalls, 0)
            releaseActive.open()
            active.await()
            session.send(WebSocketFrame(WebSocketOpcode.Binary, payload: [3u8]))
            @Expect(wire.outbound(), [0x82u8, 0x01u8, 1u8, 0x82u8, 0x01u8, 3u8])
        } finally {
            releaseActive.open()
            session.close()
        }
        @Expect(wire.terminal.abortCalls, 1)
    }

    @TestCase
    func missingCryptoProviderFailsWithoutFallback(): Unit {
        let wire = WsWire()
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Client, WsFailingCrypto())
        try {
            let error = @AssertThrows[WebSocketException](session.send(
                WebSocketFrame(WebSocketOpcode.Binary, payload: [1u8])
            ))
            @Expect(error.code, WebSocketErrorCode.CryptoFailure)
            @Expect(session.isClosed())
        } finally {
            session.close(options: IOOptions())
        }
    }
}

@When[test]
private class WsRouteCalls <: HttpConnectionAssembly {
    var calls = 0
    public prop clock: Clock { get() { SystemClock() } }
    public func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex {
        calls++
        throw IllegalStateException("unexpected route acquisition")
    }
}

/*
 * One deterministic provider that counts handshake work. The counts are the
 * only evidence that a refused upgrade stayed one logical attempt: no test
 * owns a production request counter on this lane.
 */
@When[test]
private class WsAttemptCrypto <: WebSocketCrypto {
    private let keyBytes: Array<Byte>
    private let accept: String
    var keyCalls = 0
    var digestCalls = 0

    init(accept: String) {
        this.keyBytes = Array<Byte>(16, repeat: 0u8)
        this.accept = accept
    }

    public func randomBytes(size: Int64): Array<Byte> {
        keyCalls++
        if (size != keyBytes.size) { throw IllegalStateException("unexpected WebSocket key length") }
        keyBytes.clone()
    }

    public func sha1Base64(_: Array<Byte>): String {
        digestCalls++
        accept
    }
}

/*
 * A routed client whose single live upgrade slot must be handed back before
 * the next upgrade is assembled. The rule is the fixture's own admission
 * boundary: a retained duplex keeps the slot occupied and fails the next dial.
 */
@When[test]
private class WsClientUpgradeRoute <: HttpConnectionAssembly {
    private let wires: Array<WsWire>
    var calls = 0

    init(wires: Array<WsWire>) { this.wires = wires }

    public prop clock: Clock { get() { SystemClock() } }

    public func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex {
        if (calls >= wires.size) { throw IllegalStateException("unexpected extra WebSocket upgrade dial") }
        if (calls > 0) {
            let previous = wires[calls - 1]
            if (previous.terminal.closeCalls + previous.terminal.abortCalls == 0) {
                throw IllegalStateException("the previous WebSocket upgrade was still retained")
            }
        }
        let wire = wires[calls]
        calls++
        wire.duplex()
    }
}

@When[test]
@Test
class WebSocketHandshakeTest {
    @TestCase
    func handshakeHeadIsOriginFormAndManagesItsOwnFields(): Unit {
        let origin = HttpOrigin.parse("https://example.test/chat?room=1")
        let request = WebSocketHandshakeRequest(origin,
            protocols: ["chat", "superchat"],
            headers: HttpHeaders.builder().add("User-Agent", "oros").build())
        let crypto = WsFixedCrypto(keyBytes: Array<Byte>(16, repeat: 0u8))
        let head = handshakeHead(request, webSocketKey(crypto))
        @Expect(head.startsWith("GET /chat?room=1 HTTP/1.1\r\n"))
        @Expect(head.contains("Host: example.test\r\n"))
        @Expect(head.contains("Upgrade: websocket\r\n"))
        @Expect(head.contains("Connection: Upgrade\r\n"))
        @Expect(head.contains("Sec-WebSocket-Version: 13\r\n"))
        @Expect(head.contains("Sec-WebSocket-Protocol: chat, superchat\r\n"))
        @Expect(head.contains("User-Agent: oros\r\n"))
        @Expect(head.endsWith("\r\n\r\n"))
        /* 16 zero bytes encode to this canonical 24-byte key. */
        @Expect(head.contains("Sec-WebSocket-Key: AAAAAAAAAAAAAAAAAAAAAA==\r\n"))

        for (managed in ["Connection", "Upgrade", "Host", "Sec-WebSocket-Key", "Content-Length"]) {
            var rejected = false
            try {
                let _ = WebSocketHandshakeRequest(origin,
                    headers: HttpHeaders.builder().add(managed, "x").build())
            } catch (_: IllegalArgumentException) {
                rejected = true
            }
            @Expect(rejected)
        }
        var duplicate = false
        try {
            let _ = WebSocketHandshakeRequest(origin, protocols: ["chat", "chat"])
        } catch (_: IllegalArgumentException) {
            duplicate = true
        }
        @Expect(duplicate)
    }

    @TestCase
    func acceptKeyUsesTheProviderAndRejectsMismatch(): Unit {
        let crypto = WsFixedCrypto(accept: "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
        @Expect(webSocketAcceptKey("dGhlIHNhbXBsZSBub25jZQ==", crypto),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
        @AssertThrows[IllegalArgumentException](webSocketAcceptKey("short", crypto))

        let failing = @AssertThrows[WebSocketException](
            webSocketAcceptKey("dGhlIHNhbXBsZSBub25jZQ==", WsFailingCrypto())
        )
        @Expect(failing.code, WebSocketErrorCode.CryptoFailure)
    }

    @TestCase
    func successfulUpgradeDeliversPrefetchedBytesExactlyOnce(): Unit {
        let wire = WsWire(perRead: 4096)
        let crypto = WsFixedCrypto(accept: "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
        let origin = HttpOrigin.parse("https://example.test/chat")
        let key = webSocketKey(crypto)
        let head = ("HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: ${webSocketAcceptKey(key, crypto)}\r\n" +
            "Sec-WebSocket-Protocol: chat\r\n\r\n").toArray()
        let framed = wsPlainFrame(0x01u8, true, "hi".toArray())
        /* One feed holds the response head and the first frame, so the parser's
         * remainder path is the only way the frame can arrive. */
        wire.feed(head)
        wire.feed(framed)

        let offered = WebSocketHandshakeRequest(origin, protocols: ["chat"])
        let session = connectWebSocket(wire.duplex(), offered, crypto)
        try {
            @Expect(session.subProtocol, Some("chat"))
            let frame = session.receive()
            @Expect(frame.opcode, WebSocketOpcode.Text)
            @Expect(frame.payload, "hi".toArray())
            /* The client wrote a managed origin-form head. */
            let outbound = String.fromUtf8(wire.outbound())
            @Expect(outbound.startsWith("GET /chat HTTP/1.1\r\n"))
            @Expect(outbound.contains("Upgrade: websocket\r\n"))
            @Expect(outbound.contains("Sec-WebSocket-Version: 13\r\n"))
        } finally {
            session.close(options: IOOptions())
        }
        @Expect(wire.terminal.abortCalls + wire.terminal.closeCalls, 1)
    }

    @TestCase
    func refusedUpgradeAbortsTheDuplexAndReportsTheStatus(): Unit {
        let wire = WsWire()
        wire.feed("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".toArray())
        let crypto = WsFixedCrypto(accept: "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
        let origin = HttpOrigin.parse("https://example.test/chat")
        let error = @AssertThrows[WebSocketException](connectWebSocket(
            wire.duplex(), WebSocketHandshakeRequest(origin), crypto))
        @Expect(error.code, WebSocketErrorCode.HandshakeFailed)
        @Expect(wire.terminal.abortCalls, 1)
        @Expect(wire.terminal.closeCalls, 0)
    }

    @TestCase
    func acceptMismatchAbortsExactlyOnce(): Unit {
        let wire = WsWire()
        wire.feed(("HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: wrong\r\n\r\n").toArray())
        let crypto = WsFixedCrypto(accept: "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
        let origin = HttpOrigin.parse("https://example.test/chat")
        let error = @AssertThrows[WebSocketException](connectWebSocket(
            wire.duplex(), WebSocketHandshakeRequest(origin), crypto))
        @Expect(error.code, WebSocketErrorCode.HandshakeFailed)
        @Expect(wire.terminal.abortCalls, 1)
    }

    /*
     * The routed entry rejects the wrong accept and retires its duplex. The
     * fixture requires retirement before any next dial; it does not expose
     * pool request counts or logical completion events.
     */
    @TestCase
    func wrongAcceptFailsOneClientAttemptAndFreesTheRouteForTheNextUpgrade(): Unit {
        let rejected = WsWire()
        rejected.feed(("HTTP/1.1 101 Switching Protocols\r\n" +
            "Connection: Upgrade\r\n" +
            "Upgrade: websocket\r\n" +
            "Sec-WebSocket-Accept: wrong\r\n\r\n").toArray())
        let accepted = WsWire()
        accepted.feed(("HTTP/1.1 101 Switching Protocols\r\n" +
            "Connection: Upgrade\r\n" +
            "Upgrade: websocket\r\n" +
            "Sec-WebSocket-Accept: fixed\r\n\r\n").toArray())
        accepted.feed(wsPlainFrame(0x01u8, true, "after".toArray()))
        let assembly = WsClientUpgradeRoute([rejected, accepted])
        let route = HttpRoute(assembly)
        let crypto = WsAttemptCrypto("fixed")
        let error = @AssertThrows[WebSocketException](connectWebSocket(route,
            WebSocketUrl.parse("ws://example.test/chat"), crypto))
        @Expect(error.code, WebSocketErrorCode.HandshakeFailed)
        // One key and digest for the rejected handshake.
        @Expect(crypto.keyCalls, 1)
        @Expect(crypto.digestCalls, 1)
        // The route reached one duplex and aborted it.
        @Expect(rejected.terminal.abortCalls, 1)
        @Expect(rejected.terminal.closeCalls, 0)
        @Expect(assembly.calls, 1)
        // This fixture allows the next dial only after the previous terminal.
        let session = connectWebSocket(route, WebSocketUrl.parse("ws://example.test/chat?next"), crypto)
        try {
            @Expect(session.subProtocol.isNone())
            let frame = session.receive()
            @Expect(frame.opcode, WebSocketOpcode.Text)
            @Expect(frame.payload, "after".toArray())
            @Expect(crypto.keyCalls, 2)
            @Expect(crypto.digestCalls, 2)
            @Expect(String.fromUtf8(accepted.outbound()).startsWith("GET /chat?next HTTP/1.1\r\n"))
        } finally {
            session.close(options: IOOptions())
        }
        @Expect(accepted.terminal.abortCalls + accepted.terminal.closeCalls, 1)
        @Expect(rejected.terminal.abortCalls, 1)
        @Expect(assembly.calls, 2)
    }

    /*
     * The generic HTTP/1 switch lane cannot validate `Sec-WebSocket-Accept`
     * (that digest belongs to the routed WebSocket entry above), but it is the
     * one client operation whose admission quota is observable. A 101 the
     * client refuses must therefore release the client's only connection slot
     * before a valid next switch is admitted; both facts come from the
     * client's own ledger, not from a test counter.
     */
    @TestCase
    func pooledSwitchRefusalReclaimsItsOnlyQuotaBeforeTheNextUpgrade(): Unit {
        let rejected = WsWire()
        rejected.feed(("HTTP/1.1 101 Switching Protocols\r\n" +
            "Connection: Upgrade\r\n" +
            "Upgrade: other\r\n\r\n").toArray())
        let accepted = WsWire()
        accepted.feed(("HTTP/1.1 101 Switching Protocols\r\n" +
            "Connection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\nframe").toArray())
        let assembly = WsClientUpgradeRoute([rejected, accepted])
        let route = HttpRoute(assembly)
        let client = HttpClient(route, poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1,
            maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1, maximumWaiters: 1)))
        let fields = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1").build()
        try {
            let failure = @AssertThrows[HttpAssemblyException](client.upgrade("http://example.test/chat",
                Http1ClientRequest(HttpMethod("GET"), headers: fields)))
            @Expect(failure.code == HttpAssemblyErrorCode.UnsupportedUpgrade)
            @Expect(rejected.terminal.abortCalls, 1)
            @Expect(rejected.terminal.closeCalls, 0)
            let freed = client.observationSnapshot()
            @Expect(freed.leasedConnections + freed.idleConnections + freed.connectingConnections +
                freed.drainingConnections, 0)
            @Expect(freed.queuedRequests, 0)
            /* The single quota is genuinely available: the next switch is
             * admitted, and its transferred owner reads the prefetched bytes. */
            let tunnel = match (client.upgrade("http://example.test/chat",
                Http1ClientRequest(HttpMethod("GET"), headers: fields))) {
                case Http1UpgradeResult.Upgraded(_, protocol, value, _) =>
                    @Expect(protocol, "review/1")
                    value
                case Http1UpgradeResult.Refused(_) => throw IllegalStateException("the second 101 must switch")
            }
            @Expect(assembly.calls, 2)
            @Expect(client.observationSnapshot().drainingConnections, 1)
            let bytes = Array<Byte>(5, repeat: 0u8)
            @Expect(tunnel.reader.read(bytes, options: IOOptions()), 5)
            @Expect(String.fromUtf8(bytes), "frame")
            tunnel.close()
            let settled = client.observationSnapshot()
            @Expect(settled.leasedConnections + settled.idleConnections + settled.connectingConnections +
                settled.drainingConnections, 0)
        } finally { client.close() }
    }

    @TestCase
    func routePreflightRefusesBeforeResolutionOrDial(): Unit {
        let events = WsRouteCalls()
        let route = HttpRoute(events)
        let url = WebSocketUrl.parse("ws://peer.example.test/chat")
        let crypto = WsFailingCrypto()
        let secure = @AssertThrows[HttpAssemblyException](connectWebSocket(route,
            WebSocketUrl.parse("wss://peer.example.test/chat"), crypto))
        @Expect(secure.code == HttpAssemblyErrorCode.SecureRouteUnavailable)
        let _ = @AssertThrows[IllegalArgumentException](connectWebSocket(route, url, crypto,
            headers: HttpHeadersBuilder().add("Upgrade", "websocket").build()))
        let source = CancellationSource(); source.cancel()
        let stopped = @AssertThrows[IOException](connectWebSocket(route, url, crypto, options: IOOptions(token: source.token)))
        @Expect(stopped.kind, IOErrorKind.Cancelled); @Expect(events.calls, 0)
    }

    @TestCase
    func refusedKeyAndOtherProtocolReleaseOwnedDuplex(): Unit {
        let origin = HttpOrigin.parse("http://example.test/chat")
        let names = ["chat"]
        let request = WebSocketHandshakeRequest(origin, protocols: names)
        names[0] = "other"; request.protocols[0] = "other"
        @Expect(request.protocols[0], "chat")
        let local = WsWire()
        let key = @AssertThrows[WebSocketException](connectWebSocket(local.duplex(), request, WsFailingCrypto()))
        @Expect(key.code, WebSocketErrorCode.CryptoFailure); @Expect(local.outbound().size, 0)
        @Expect(local.terminal.abortCalls, 1); @Expect(local.terminal.closeCalls, 0)
        for ((connection, upgrade) in [("keep-alive", "websocket"), ("Upgrade", "other")]) {
            let wire = WsWire()
            wire.feed(("HTTP/1.1 101 Switching Protocols\r\nConnection: ${connection}\r\nUpgrade: ${upgrade}\r\n" +
                "Sec-WebSocket-Accept: fixed\r\n\r\n").toArray())
            let e = @AssertThrows[WebSocketException](connectWebSocket(wire.duplex(), request, WsFixedCrypto()))
            @Expect(e.code, WebSocketErrorCode.HandshakeFailed)
            @Expect(wire.terminal.abortCalls, 1); @Expect(wire.terminal.closeCalls, 0)
        }
    }
}

/* ---- HTTP/1.1 server handshake: identity and pre-write validation ---- */

/*
 * A real accepted duplex for one server handshake: the request head plus the
 * bytes the server writes. `Http1ServerConnection` parses the head itself, so
 * these cases exercise production admission rather than a fabricated request.
 */
@When[test]
private class WsServerWire <: DirectReader & DirectWriter & DirectResource {
    private let head: ByteView
    private let reply = ByteBuffer()
    private var offset: Int64 = 0
    var terminations = 0

    init(head: String) { this.head = ByteView(head) }

    public prop clock: Clock { get() { SystemClock() } }
    public func isClosed(): Bool { terminations != 0 }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.checkClock(clock)
        if (offset >= head.size) { return 0 }
        let count = min(destination.size, head.size - offset)
        head.slice(offset, count).copyTo(destination, destinationOffset: 0)
        offset += count
        count
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        options.checkClock(clock)
        reply.append(source)
        source.size
    }

    public func close(options!: IOOptions = IOOptions()): Unit { terminations++ }
    public func abort(): Unit { terminations++ }

    func text(): String { String.fromUtf8(reply.toArray()) }
    func length(): Int64 { reply.length }
    func serve(): Http1ServerConnection {
        Http1ServerConnection(HttpDuplex(this, this, this), ownership: Http1ConnectionOwnership.Owned)
    }
}

@When[test]
private let WsCanonicalKey = "dGhlIHNhbXBsZSBub25jZQ=="

/* Counts non-overlapping occurrences, so a duplicated response field is visible. */
@When[test]
private func occurrencesOf(text: String, needle: String): Int64 {
    let haystack = text.toArray()
    let target = needle.toArray()
    if (target.size == 0) { return 0 }
    var found: Int64 = 0
    var start: Int64 = 0
    while (start + target.size <= haystack.size) {
        var matched = true
        for (index in 0..target.size) {
            if (haystack[start + index] != target[index]) {
                matched = false
                break
            }
        }
        if (matched) {
            found++
            start += target.size
        } else {
            start++
        }
    }
    found
}

@When[test]
private func wsUpgradeHead(key!: String = WsCanonicalKey, version!: String = "13",
    protocolOffer!: ?String = None<String>, extra!: String = "",
    method!: String = "GET", target!: String = "/chat"): String {
    var head = "${method} ${target} HTTP/1.1\r\nHost: example.test\r\n" +
        "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
        "Sec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: ${version}\r\n"
    if (let Some(value) <- protocolOffer) { head += "Sec-WebSocket-Protocol: ${value}\r\n" }
    head += extra
    head + "\r\n"
}

/*
 * The RFC 6455 §4.2 example provider: SHA-1 over the canonical sample nonce,
 * so a wire test can compare the real `Sec-WebSocket-Accept` value instead of
 * a constant that would hide a wrong key or a wrong construction.
 */
@When[test]
private class WsRfcCrypto <: WebSocketCrypto {
    var digestCalls = 0
    private let accept: String

    init(accept!: String = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") { this.accept = accept }

    public func randomBytes(size: Int64): Array<Byte> { Array<Byte>(size, repeat: 7u8) }
    public func sha1Base64(input: Array<Byte>): String {
        digestCalls++
        accept
    }
}

/* Counts digest calls only, to prove a foreign or stale head runs none. */
@When[test]
private class WsCountingCrypto <: WebSocketCrypto {
    var digestCalls = 0

    public func randomBytes(size: Int64): Array<Byte> { Array<Byte>(size, repeat: 7u8) }
    public func sha1Base64(_: Array<Byte>): String {
        digestCalls++
        "accept-for-server"
    }
}

@Test
class Http1WebSocketServerHandshakeTest {
    @TestCase
    func aRealPendingOfferSwitchesOnceWithItsOwnKey(): Unit {
        let wire = WsServerWire(wsUpgradeHead(protocolOffer: Some("chat")))
        let server = wire.serve()
        let request = server.nextRequest().getOrThrow()
        let result = acceptWebSocket(server, request, WsRfcCrypto(), subProtocol: Some("chat"))
        let session = match (result) {
            case Http1WebSocketResult.Connected(value) => value
            case Http1WebSocketResult.Rejected =>
                throw IllegalStateException("a valid offer was refused")
        }
        try { @Expect(session.subProtocol, Some("chat")) }
        finally { session.close(options: IOOptions()) }

        let wireText = wire.text()
        @Expect(occurrencesOf(wireText, "HTTP/1.1 101 Switching Protocols\r\n"), 1)
        @Expect(occurrencesOf(wireText, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"), 1)
        @Expect(occurrencesOf(wireText, "Sec-WebSocket-Protocol: chat\r\n"), 1)
        @Expect(occurrencesOf(wireText, "Sec-WebSocket-Accept:"), 1)
        @Expect(server.isDetached)
    }

    @TestCase
    func aForeignHeadEmitsNoBytesAndLeavesThePendingRequestAnswerable(): Unit {
        let wire = WsServerWire(wsUpgradeHead())
        let server = wire.serve()
        let request = server.nextRequest().getOrThrow()
        /* A different head than the one this connection is holding. */
        let stranger = Http1RequestHead(HttpMethod("GET"), "/chat", HttpVersion.Http11,
            HttpHeaders.builder()
                .add("Host", "example.test")
                .add("Connection", "Upgrade")
                .add("Upgrade", "websocket")
                .add("Sec-WebSocket-Key", "AAAAAAAAAAAAAAAAAAAAAA==")
                .add("Sec-WebSocket-Version", "13")
                .build(),
            Http1BodyFraming.Empty)
        var refused = false
        try {
            let _ = acceptWebSocket(server, Http1ServerRequest(stranger,
                Http1BodyReader(Http1BodyFraming.Empty, DirectBytesReader(ByteView.empty))), WsRfcCrypto())
        } catch (_: IllegalStateException) {
            refused = true
        }
        @Expect(refused)
        /* Nothing was written and the real request is still the pending one. */
        @Expect(wire.length(), 0)
        @Expect(!server.isDetached)
        let release = server.sendResponse(Http1ServerResponse(400u16, reason: "Bad Request",
            headers: HttpHeaders()), options: IOOptions())
        @Expect(release == Http1Release.Reusable)
        @Expect(occurrencesOf(wire.text(), "HTTP/1.1 400 Bad Request\r\n"), 1)
        @Expect(occurrencesOf(wire.text(), "101 Switching Protocols"), 0)
        @Expect(occurrencesOf(wire.text(), "Sec-WebSocket-Accept"), 0)
        @Expect(!refEq(request.head, stranger))
        server.close()
    }

    @TestCase
    func badVersionRefusesBeforeSwitchAndKeepsHttp(): Unit {
        let wire = WsServerWire(wsUpgradeHead(version: "8"))
        let server = wire.serve()
        let request = server.nextRequest().getOrThrow()
        let result = acceptWebSocket(server, request, WsRfcCrypto())
        match (result) {
            case Http1WebSocketResult.Rejected => ()
            case _ => throw IllegalStateException("version 8 was accepted")
        }
        let text = wire.text()
        @Expect(text.startsWith("HTTP/1.1 426 Upgrade Required\r\n"))
        @Expect(occurrencesOf(text, "Sec-WebSocket-Version: 13\r\n"), 1)
        @Expect(occurrencesOf(text, "Sec-WebSocket-Accept"), 0)
        @Expect(!server.isDetached)
        server.close()
    }

    @TestCase
    func nonGetAndBodyBearingOffersAreRefusedBeforeAnyBytes(): Unit {
        let postWire = WsServerWire(wsUpgradeHead(method: "POST"))
        let postServer = postWire.serve()
        let postRequest = postServer.nextRequest().getOrThrow()
        match (acceptWebSocket(postServer, postRequest, WsRfcCrypto())) {
            case Http1WebSocketResult.Rejected => ()
            case _ => throw IllegalStateException("a POST offer was accepted")
        }
        @Expect(postWire.text().startsWith("HTTP/1.1 400 Bad Request\r\n"))
        @Expect(occurrencesOf(postWire.text(), "101"), 0)
        @Expect(!postServer.isDetached)
        postServer.close()

        let bodyWire = WsServerWire("GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
            "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
            "Sec-WebSocket-Key: ${WsCanonicalKey}\r\nSec-WebSocket-Version: 13\r\n" +
            "Content-Length: 3\r\n\r\nabc")
        let bodyServer = bodyWire.serve()
        let bodyRequest = bodyServer.nextRequest().getOrThrow()
        match (acceptWebSocket(bodyServer, bodyRequest, WsRfcCrypto())) {
            case Http1WebSocketResult.Rejected => ()
            case _ => throw IllegalStateException("a body-bearing offer was accepted")
        }
        @Expect(bodyWire.text().startsWith("HTTP/1.1 400 Bad Request\r\n"))
        @Expect(occurrencesOf(bodyWire.text(), "101"), 0)
        bodyServer.close()
    }

    @TestCase
    func nonCanonicalOrDuplicateKeyRefusesWithoutA101(): Unit {
        for (head in [
            wsUpgradeHead(key: "not-canonical"),
            wsUpgradeHead(key: "dGhlIHNhbXBsZSBub25jZQ"),
            wsUpgradeHead(extra: "Sec-WebSocket-Key: ${WsCanonicalKey}\r\n")
        ]) {
            let wire = WsServerWire(head)
            let server = wire.serve()
            let request = server.nextRequest().getOrThrow()
            match (acceptWebSocket(server, request, WsRfcCrypto())) {
                case Http1WebSocketResult.Rejected => ()
                case _ => throw IllegalStateException("an unusable key was accepted")
            }
            @Expect(wire.text().startsWith("HTTP/1.1 400 Bad Request\r\n"))
            @Expect(occurrencesOf(wire.text(), "Sec-WebSocket-Accept"), 0)
            @Expect(!server.isDetached)
            server.close()
        }
    }

    @TestCase
    func anExtensionOfferIsIgnoredButTheOfferStillSwitches(): Unit {
        let wire = WsServerWire(wsUpgradeHead(
            extra: "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits\r\n"))
        let server = wire.serve()
        let request = server.nextRequest().getOrThrow()
        let result = acceptWebSocket(server, request, WsRfcCrypto())
        match (result) {
            case Http1WebSocketResult.Connected(session) =>
                try { @Expect(session.subProtocol, None<String>) }
                finally { session.close(options: IOOptions()) }
            case Http1WebSocketResult.Rejected =>
                throw IllegalStateException("a legal extension offer was refused")
        }
        let text = wire.text()
        @Expect(occurrencesOf(text, "HTTP/1.1 101 Switching Protocols\r\n"), 1)
        /* No extension response field: the offer was ignored, not negotiated. */
        @Expect(occurrencesOf(text, "Sec-WebSocket-Extensions"), 0)
        @Expect(server.isDetached)
    }

    @TestCase
    func anUnofferedSelectionIsACallerErrorAndWritesNothing(): Unit {
        let wire = WsServerWire(wsUpgradeHead(protocolOffer: Some("chat")))
        let server = wire.serve()
        let request = server.nextRequest().getOrThrow()
        var refused = false
        try {
            let _ = acceptWebSocket(server, request, WsRfcCrypto(), subProtocol: Some("other"))
        } catch (_: IllegalArgumentException) {
            refused = true
        }
        @Expect(refused)
        @Expect(wire.length(), 0)
        @Expect(!server.isDetached)
        @Expect(occurrencesOf(wire.text(), "Sec-WebSocket-Accept"), 0)
        server.close()
    }

    @TestCase
    func aFailingCryptoProviderRefusesBeforeTheHeadIsWritten(): Unit {
        let wire = WsServerWire(wsUpgradeHead())
        let server = wire.serve()
        let request = server.nextRequest().getOrThrow()
        var failed = false
        try {
            let _ = acceptWebSocket(server, request, WsFailingCrypto())
        } catch (_: WebSocketException) {
            failed = true
        }
        @Expect(failed)
        @Expect(wire.length(), 0)
        @Expect(!server.isDetached)
        server.close()
    }
}

/*
 * The claimed transaction, not the caller, decides when crypto runs. These
 * cases keep the remaining RFC 6455 §4.2.1 and RFC 9110 §15.5.22 obligations
 * that the echo-provider case above cannot see: a real accept digest, an
 * `Upgrade` token matched case-insensitively in a list, malformed peer fields
 * answered with `400`, a valid extension offer left unselected, and the
 * `Upgrade`/`Connection` advertisement a `426` must carry.
 */
@When[test]
private class WsSlowServerWire <: DirectReader & DirectWriter & DirectResource {
    private let head: ByteView
    private let reply = ByteBuffer()
    private var offset: Int64 = 0
    var closes = 0
    var aborts = 0
    /* Fails the first write after the 101 head has been accepted. */
    var failAfterSwitch = false
    private var sawSwitch = false

    init(head: String) { this.head = ByteView(head) }

    public prop clock: Clock { get() { SystemClock() } }
    public func isClosed(): Bool { closes + aborts != 0 }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.checkClock(clock)
        if (offset >= head.size) { return 0 }
        let count = min(destination.size, head.size - offset)
        head.slice(offset, count).copyTo(destination, destinationOffset: 0)
        offset += count
        count
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        options.checkClock(clock)
        reply.append(source)
        if (sawSwitch && failAfterSwitch) {
            throw IOException(IOErrorKind.BrokenPipe, 0)
        }
        sawSwitch = true
        source.size
    }

    public func close(options!: IOOptions = IOOptions()): Unit { closes++ }
    public func abort(): Unit { aborts++ }

    func text(): String { String.fromUtf8(reply.toArray()) }
    func length(): Int64 { reply.length }
    func serve(): Http1ServerConnection {
        Http1ServerConnection(HttpDuplex(this, this, this), ownership: Http1ConnectionOwnership.Owned)
    }
}

@When[test]
private func wsExtensionHead(extra: String): String {
    wsUpgradeHead(extra: "Sec-WebSocket-Extensions: ${extra}\r\n")
}

@When[test]
private func extensionFields(values: Array<String>): String {
    let builder = StringBuilder()
    for (value in values) { builder.append("Sec-WebSocket-Extensions: ${value}\r\n") }
    builder.toString()
}

@When[test]
private func wsRefusalText(server: Http1ServerConnection, wire: WsServerWire,
    result: Http1WebSocketResult): String {
    match (result) {
        case Http1WebSocketResult.Rejected => ()
        case Http1WebSocketResult.Connected(session) =>
            session.close(options: IOOptions())
            throw IllegalStateException("the offer should have been refused")
    }
    @Expect(!server.isDetached)
    wire.text()
}

@Test
class Http1WebSocketServerOfferConformanceTest {
    @TestCase
    func theServerComputesTheRfcAcceptDigestAndWritesOneSwitchHead(): Unit {
        let wire = WsServerWire(wsUpgradeHead(protocolOffer: Some("chat, superchat")))
        let server = wire.serve()
        let request = server.nextRequest().getOrThrow()
        let result = acceptWebSocket(server, request, WsRfcCrypto(), subProtocol: Some("superchat"))
        let session = match (result) {
            case Http1WebSocketResult.Connected(value) => value
            case Http1WebSocketResult.Rejected =>
                throw IllegalStateException("a valid offer was refused")
        }
        try { @Expect(session.subProtocol, Some("superchat")) }
        finally { session.close(options: IOOptions()) }
        let text = wire.text()
        @Expect(text.startsWith("HTTP/1.1 101 Switching Protocols\r\n"))
        /* RFC 6455 §1.3: base64(SHA-1("dGhlIHNhbXBsZSBub25jZQ==" + GUID)). */
        @Expect(occurrencesOf(text, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"), 1)
        @Expect(occurrencesOf(text, "Sec-WebSocket-Protocol: superchat\r\n"), 1)
        @Expect(occurrencesOf(text, "Sec-WebSocket-Protocol:"), 1)
        @Expect(occurrencesOf(text, "Upgrade: websocket\r\n"), 1)
        @Expect(occurrencesOf(text, "Connection: Upgrade\r\n"), 1)
        @Expect(occurrencesOf(text, "HTTP/1.1 101"), 1)
        @Expect(server.isDetached)
    }

    @TestCase
    func theUpgradeTokenIsMatchedCaseInsensitivelyAndNotEchoed(): Unit {
        let cases: Array<(String, String)> = [
            ("WebSocket", "websocket"),
            ("WEBSOCKET", "websocket"),
            ("websocket, other", "websocket")
        ]
        for ((offered, advertised) in cases) {
            let head = "GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
                "Upgrade: ${offered}\r\nConnection: keep-alive, UpGrAdE\r\n" +
                "Sec-WebSocket-Key: ${WsCanonicalKey}\r\nSec-WebSocket-Version: 13\r\n\r\n"
            let wire = WsServerWire(head)
            let server = wire.serve()
            let request = server.nextRequest().getOrThrow()
            let result = acceptWebSocket(server, request, WsRfcCrypto())
            match (result) {
                case Http1WebSocketResult.Connected(session) =>
                    try { @Expect(session.subProtocol, None<String>) }
                    finally { session.close(options: IOOptions()) }
                case Http1WebSocketResult.Rejected =>
                    throw IllegalStateException("Upgrade ${offered} was refused")
            }
            let text = wire.text()
            /* The selected protocol is the server's token, never the offer text. */
            @Expect(occurrencesOf(text, "Upgrade: ${advertised}\r\n"), 1)
            @Expect(occurrencesOf(text, "Upgrade:"), 1)
            @Expect(occurrencesOf(text, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"), 1)
        }
    }

    @TestCase
    func malformedSubprotocolOffersAreRefusedWithBadRequest(): Unit {
        /* Empty element, non-token element, repeat, and a quoted token are
         * malformed peer input; OWS around a token and a distinct list are
         * legal offers that must still switch. */
        let cases: Array<(String, ?String, Bool)> = [
            ("\"chat\"", None<String>, false),
            ("chat,,superchat", None<String>, false),
            ("chat, chat", None<String>, false),
            ("ch at", None<String>, false),
            ("chat ", Some("chat"), true),
            ("chat, superchat", Some("chat"), true)
        ]
        for ((offer, selected, legal) in cases) {
            let wire = WsServerWire(wsUpgradeHead(protocolOffer: Some(offer)))
            let server = wire.serve()
            let request = server.nextRequest().getOrThrow()
            let crypto = WsCountingCrypto()
            let result = acceptWebSocket(server, request, crypto, subProtocol: selected)
            if (legal) {
                /* Distinct offered tokens are legal: this pair stays a switch. */
                match (result) {
                    case Http1WebSocketResult.Connected(session) => session.close(options: IOOptions())
                    case Http1WebSocketResult.Rejected =>
                        throw IllegalStateException("a legal offer was refused")
                }
                @Expect(occurrencesOf(wire.text(), "HTTP/1.1 101 Switching Protocols\r\n"), 1)
            } else {
                let text = wsRefusalText(server, wire, result)
                @Expect(text.startsWith("HTTP/1.1 400 Bad Request\r\n"))
                @Expect(occurrencesOf(text, "Sec-WebSocket-Accept"), 0)
                @Expect(crypto.digestCalls, 0)
            }
            server.close()
        }
    }

    @TestCase
    func anEmptyOrDuplicateSubprotocolSelectionIsRefusedBeforeTheSwitch(): Unit {
        let cases: Array<(String, ?String)> = [
            ("Sec-WebSocket-Protocol: \r\n", Some("chat")),
            ("Sec-WebSocket-Protocol: chat\r\nSec-WebSocket-Protocol: chat\r\n", Some("chat"))
        ]
        for ((extra, selected) in cases) {
            let wire = WsServerWire(wsUpgradeHead(extra: extra))
            let server = wire.serve()
            let request = server.nextRequest().getOrThrow()
            let text = wsRefusalText(server, wire,
                acceptWebSocket(server, request, WsRfcCrypto(), subProtocol: selected))
            @Expect(text.startsWith("HTTP/1.1 400 Bad Request\r\n"))
            @Expect(occurrencesOf(text, "101"), 0)
            server.close()
        }
    }

    @TestCase
    func aValidExtensionOfferIsLeftUnselectedButMalformedOnesAreRefused(): Unit {
        let legal = wsUpgradeHead(extra: "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits\r\n")
        let legalWire = WsServerWire(legal)
        let legalServer = legalWire.serve()
        let legalRequest = legalServer.nextRequest().getOrThrow()
        match (acceptWebSocket(legalServer, legalRequest, WsRfcCrypto())) {
            case Http1WebSocketResult.Connected(session) => session.close(options: IOOptions())
            case Http1WebSocketResult.Rejected =>
                throw IllegalStateException("a legal extension offer was refused")
        }
        @Expect(occurrencesOf(legalWire.text(), "Sec-WebSocket-Extensions"), 0)
        @Expect(occurrencesOf(legalWire.text(), "HTTP/1.1 101 Switching Protocols\r\n"), 1)

        /*
         * `1#extension` allows empty members around a real member, but a quoted
         * value must decode to a nonempty HTTP token (RFC 6455 §9.1). The
         * member count is over the whole offer, so `,` plus `permessage-deflate`
         * equals `, , permessage-deflate` and must not be refused per field.
         */
        let cases: Array<(Array<String>, Bool)> = [
            (["permessage-deflate; =x"], true),
            (["permessage-deflate;"], true),
            (["permessage-deflate; p=\"unterminated"], true),
            (["permessage-deflate; p=\"\""], true),
            (["permessage-deflate; p=\"a,b\""], true),
            (["permessage-deflate; p=\"a\\,b\""], true),
            ([""], true),
            (["   "], true),
            ([","], true),
            (["permessage-deflate; p=\"chat\""], false),
            (["permessage-deflate; p=\"ch\\at\""], false),
            (["permessage-deflate, "], false),
            ([", permessage-deflate"], false),
            (["permessage-deflate, , other"], false),
            ([",", "permessage-deflate"], false),
            ([" , ", "permessage-deflate"], false),
            ([",", "permessage-deflate, other"], false),
            ([",", ",", "permessage-deflate"], false),
            ([" ", "permessage-deflate"], false)
        ]
        for ((fields, expected) in cases) {
            let wire = WsServerWire(wsUpgradeHead(extra: extensionFields(fields)))
            let server = wire.serve()
            let request = server.nextRequest().getOrThrow()
            let crypto = WsCountingCrypto()
            let result = acceptWebSocket(server, request, crypto)
            if (expected) {
                let text = wsRefusalText(server, wire, result)
                @Expect(text.startsWith("HTTP/1.1 400 Bad Request\r\n"))
                @Expect(crypto.digestCalls, 0)
                @Expect(occurrencesOf(text, "Sec-WebSocket-Accept"), 0)
            } else {
                match (result) {
                    case Http1WebSocketResult.Connected(session) => session.close(options: IOOptions())
                    case Http1WebSocketResult.Rejected =>
                        throw IllegalStateException("a legal extension list was refused: ${fields}")
                }
                @Expect(occurrencesOf(wire.text(), "Sec-WebSocket-Extensions"), 0)
            }
            server.close()
        }
    }

    @TestCase
    func aVersionRefusalCarriesTheUpgradeAdvertisementAndStaysHttp(): Unit {
        let wire = WsServerWire(wsUpgradeHead(version: "8"))
        let server = wire.serve()
        let request = server.nextRequest().getOrThrow()
        match (acceptWebSocket(server, request, WsRfcCrypto())) {
            case Http1WebSocketResult.Rejected => ()
            case _ => throw IllegalStateException("version 8 was accepted")
        }
        let text = wire.text()
        @Expect(text.startsWith("HTTP/1.1 426 Upgrade Required\r\n"))
        @Expect(occurrencesOf(text, "Sec-WebSocket-Version: 13\r\n"), 1)
        @Expect(occurrencesOf(text, "Upgrade: websocket\r\n"), 1)
        @Expect(occurrencesOf(text, "Connection: upgrade\r\n"), 1)
        /* Ordinary framing: the refusal is a complete empty message. */
        @Expect(occurrencesOf(text, "Content-Length: 0\r\n"), 1)
        @Expect(occurrencesOf(text, "Sec-WebSocket-Accept"), 0)
        @Expect(!server.isDetached)
        /* The refused request is answered, so the connection stays usable HTTP. */
        @Expect(server.isReusable)
        server.close()
    }

    @TestCase
    func aForeignOrStaleRequestRunsNoCryptoAndWritesNoBytes(): Unit {
        let wire = WsServerWire(wsUpgradeHead())
        let server = wire.serve()
        let request = server.nextRequest().getOrThrow()
        let stranger = Http1RequestHead(HttpMethod("GET"), "/chat", HttpVersion.Http11,
            HttpHeaders.builder()
                .add("Host", "example.test")
                .add("Connection", "Upgrade")
                .add("Upgrade", "websocket")
                .add("Sec-WebSocket-Key", "AAAAAAAAAAAAAAAAAAAAAA==")
                .add("Sec-WebSocket-Version", "13")
                .build(),
            Http1BodyFraming.Empty)
        let crypto = WsCountingCrypto()
        var refused = false
        try {
            let _ = acceptWebSocket(server, Http1ServerRequest(stranger,
                Http1BodyReader(Http1BodyFraming.Empty, DirectBytesReader(ByteView.empty))), crypto)
        } catch (_: IllegalStateException) {
            refused = true
        }
        @Expect(refused)
        @Expect(crypto.digestCalls, 0)
        @Expect(wire.length(), 0)

        /* A second, real decision consumes the request; replaying it is stale. */
        match (acceptWebSocket(server, request, WsRfcCrypto())) {
            case Http1WebSocketResult.Connected(session) => session.close(options: IOOptions())
            case Http1WebSocketResult.Rejected =>
                throw IllegalStateException("the pending offer was refused")
        }
        let afterSwitch = wire.length()
        var stale = false
        try {
            let _ = acceptWebSocket(server, request, crypto)
        } catch (_: Exception) {
            stale = true
        }
        @Expect(stale)
        @Expect(crypto.digestCalls, 0)
        @Expect(wire.length(), afterSwitch)
    }

    @TestCase
    func aFailingDigestUnderTheClaimLeavesTheRequestAnswerable(): Unit {
        let wire = WsServerWire(wsUpgradeHead())
        let server = wire.serve()
        let request = server.nextRequest().getOrThrow()
        var failed = false
        try {
            let _ = acceptWebSocket(server, request, WsFailingCrypto())
        } catch (_: WebSocketException) {
            failed = true
        }
        @Expect(failed)
        /* The digest failed before any byte, so the request is still pending. */
        @Expect(wire.length(), 0)
        @Expect(!server.isDetached)
        @Expect(server.sendResponse(Http1ServerResponse(400u16, reason: "Bad Request",
            headers: HttpHeaders()), options: IOOptions()) == Http1Release.Reusable)
        @Expect(occurrencesOf(wire.text(), "HTTP/1.1 400 Bad Request\r\n"), 1)
        server.close()
    }

    @TestCase
    func aPostSwitchFailureRetiresTheUpgradedDuplexExactlyOnce(): Unit {
        let wire = WsSlowServerWire(wsUpgradeHead())
        let server = wire.serve()
        let request = server.nextRequest().getOrThrow()
        webSocketAfterSwitchForTest = Some({ => throw IllegalStateException("forced post-switch failure") })
        try {
            var failed = false
            try {
                let _ = acceptWebSocket(server, request, WsRfcCrypto())
            } catch (error: IllegalStateException) {
                failed = error.message == "forced post-switch failure"
            }
            @Expect(failed)
        } finally {
            webSocketAfterSwitchForTest = None<() -> Nothing>
        }
        @Expect(occurrencesOf(wire.text(), "HTTP/1.1 101 Switching Protocols\r\n"), 1)
        @Expect(wire.aborts, 1)
        @Expect(wire.closes, 0)
    }

    @TestCase
    func aReusableRefusalHandsPipelinedBytesToTheNextRequest(): Unit {
        /*
         * The parser reads ahead, so both ordinary requests behind the rejected
         * upgrade arrive in `messageRemainder`, and the input ends there: EOF
         * after the last complete head means the final `nextRequest` returns
         * without waiting. A reusable `426` must hand the bytes back exactly
         * once, or the second read parses a duplicate or truncated suffix.
         */
        let pipelined = "GET /next HTTP/1.1\r\nHost: example.test\r\n\r\n" +
            "GET /third HTTP/1.1\r\nHost: example.test\r\n\r\n"
        let wire = WsServerWire(wsUpgradeHead(version: "8") + pipelined)
        let server = wire.serve()
        let upgrade = server.nextRequest().getOrThrow()
        match (acceptWebSocket(server, upgrade, WsRfcCrypto())) {
            case Http1WebSocketResult.Rejected => ()
            case _ => throw IllegalStateException("version 8 was accepted")
        }
        @Expect(occurrencesOf(wire.text(), "HTTP/1.1 426 Upgrade Required\r\n"), 1)
        @Expect(server.isReusable)
        let second = server.nextRequest().getOrThrow()
        @Expect(second.head.target, "/next")
        @Expect(server.sendResponse(Http1ServerResponse(200u16, reason: "OK",
            headers: HttpHeaders()), options: IOOptions()) == Http1Release.Reusable)
        let third = server.nextRequest().getOrThrow()
        @Expect(third.head.target, "/third")
        @Expect(server.sendResponse(Http1ServerResponse(200u16, reason: "OK",
            headers: HttpHeaders()), options: IOOptions()) == Http1Release.Reusable)
        /* EOF after the two carried requests: no duplicated third message. */
        @Expect(server.nextRequest().isNone())
        let text = wire.text()
        @Expect(occurrencesOf(text, "HTTP/1.1 426 Upgrade Required\r\n"), 1)
        @Expect(occurrencesOf(text, "HTTP/1.1 200 OK\r\n"), 2)
        @Expect(occurrencesOf(text, "GET /next"), 0)
        server.close()
    }

    @TestCase
    func connectionOptionsAreValidatedAsTokensBeforeTheSwitch(): Unit {
        /*
         * `Connection` is a `#token` list: mixed case and split fields are
         * valid, but a member outside the token grammar makes the request a
         * malformed handshake. Empty members follow the list rule.
         */
        let cases: Array<(String, Bool)> = [
            ("Connection: UpGrAdE\r\n", false),
            ("Connection: keep-alive, upgrade\r\n", false),
            ("Connection: upgrade\r\nConnection: close\r\n", false),
            ("Connection: Upgrade, bad name\r\n", true),
            ("Connection: upgrade, bad/name\r\n", true),
            ("Connection: Upgrade, , close\r\n", false)
        ]
        for ((connection, refused) in cases) {
            let head = "GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
                "Upgrade: websocket\r\n${connection}" +
                "Sec-WebSocket-Key: ${WsCanonicalKey}\r\nSec-WebSocket-Version: 13\r\n\r\n"
            let wire = WsServerWire(head)
            let server = wire.serve()
            let request = server.nextRequest().getOrThrow()
            let crypto = WsCountingCrypto()
            let result = acceptWebSocket(server, request, crypto)
            if (refused) {
                let text = wsRefusalText(server, wire, result)
                @Expect(text.startsWith("HTTP/1.1 400 Bad Request\r\n"))
                @Expect(crypto.digestCalls, 0)
            } else {
                match (result) {
                    case Http1WebSocketResult.Connected(session) => session.close(options: IOOptions())
                    case Http1WebSocketResult.Rejected =>
                        throw IllegalStateException("a legal Connection list was refused: ${connection}")
                }
                @Expect(occurrencesOf(wire.text(), "HTTP/1.1 101 Switching Protocols\r\n"), 1)
            }
            server.close()
        }
    }

    @TestCase
    func aLowercaseMethodAndAnUpgradeLookalikeAreRefused(): Unit {
        let cases: Array<(String, ?String)> = [
            (wsUpgradeHead(method: "get"), None<String>),
            ("GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
                "Upgrade: websocket, bad name\r\nConnection: Upgrade\r\n" +
                "Sec-WebSocket-Key: ${WsCanonicalKey}\r\nSec-WebSocket-Version: 13\r\n\r\n",
                None<String>),
            ("GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
                "Upgrade: websocketX\r\nConnection: Upgrade\r\n" +
                "Sec-WebSocket-Key: ${WsCanonicalKey}\r\nSec-WebSocket-Version: 13\r\n\r\n",
                None<String>),
            ("GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
                "Upgrade: websocket\r\n" +
                "Sec-WebSocket-Key: ${WsCanonicalKey}\r\nSec-WebSocket-Version: 13\r\n\r\n",
                None<String>)
        ]
        for ((head, selected) in cases) {
            let wire = WsServerWire(head)
            let server = wire.serve()
            let request = server.nextRequest().getOrThrow()
            let crypto = WsCountingCrypto()
            let text = wsRefusalText(server, wire,
                acceptWebSocket(server, request, crypto, subProtocol: selected))
            @Expect(text.startsWith("HTTP/1.1 400 Bad Request\r\n"))
            @Expect(crypto.digestCalls, 0)
            @Expect(occurrencesOf(text, "Sec-WebSocket-Accept"), 0)
            server.close()
        }
    }
}
