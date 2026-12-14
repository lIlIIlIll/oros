/*
 * Wire-level WebSocket conformance fixture for two upstream assertions.
 *
 * Adapted from Wirestack `src/http/websocket_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md):
 *
 *   - `fragmentedTextRejectsInvalidContinuationAtTheMessageBoundary`;
 *   - `boundedDeterministicWireMutationsAreSplitInvariantAndFailClosed`
 *     and its `m8005*` helpers, seed 8005.
 *
 * Changed for Oros: the transport is the public `HttpDuplex` (a scripted
 * `DirectReader`, a recording `DirectWriter` and one terminal) instead of
 * Wirestack's `MemoryTransport`, and `OperationContext` became
 * `oros.io.IOOptions`. The upstream seed, mutation positions, replacement and
 * bit-mask sets, read schedules 1/2/7/64, frame bound 128 and the expected
 * per-seed outcome table are kept verbatim.
 */

package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.collection.ArrayList
@When[test]
import std.core.Duration
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* Sticky fixture-bound breach: reported even if production catches the throw. */
@When[test]
private class W6Guard {
    private var breaches: Int64 = 0
    private var first: String = ""

    func breach(detail: String): Nothing {
        breaches++
        if (first.isEmpty()) { first = detail }
        throw IllegalStateException("W6 fixture bound: ${detail}")
    }

    func requireClean(stage: String): Unit {
        if (breaches != 0) {
            throw IllegalStateException("W6 fixture breach after ${stage}: ${first}")
        }
    }
}

/* One terminal, so "closed once" versus "aborted" is observable. */
@When[test]
private class W6Terminal <: DirectResource {
    var closeCalls = 0
    var abortCalls = 0

    public prop clock: Clock { get() { SystemClock() } }

    public func close(options!: IOOptions): Unit {
        let _ = options
        closeCalls++
    }
    public func abort(): Unit { abortCalls++ }
    public func isClosed(): Bool { closeCalls + abortCalls > 0 }
}

/*
 * Inbound wire bytes with the upstream `m8005` bounds: at most 192 input
 * bytes, a positive read size, at most `input + 8` read calls, EOF after the
 * stream ends, and EOF once the terminal was retired. Every breach is recorded
 * before it throws, so a later final check still fails the case even if the
 * session swallowed the exception as a transport failure.
 */
@When[test]
private class W6ScriptedReader <: DirectReader {
    private let storage = ByteBuffer()
    private let perRead: Int64
    private let terminal: W6Terminal
    private let guard: W6Guard
    private var fed: Int64 = 0
    private var consumed = 0
    var readCalls = 0

    public prop clock: Clock { get() { SystemClock() } }

    init(perRead!: Int64, terminal!: W6Terminal, guard!: W6Guard) {
        if (perRead <= 0) {
            throw IllegalArgumentException("W6 WebSocket fixture needs a positive read size")
        }
        this.perRead = perRead
        this.terminal = terminal
        this.guard = guard
    }

    func feed(bytes: Array<Byte>): Unit {
        fed += bytes.size
        if (fed > 192) { guard.breach("input exceeds 192 bytes") }
        storage.append(ByteView(bytes))
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        readCalls++
        options.checkClock(clock)
        if (readCalls > fed + 8) { guard.breach("read-call budget exceeded") }
        if (destination.size == 0) { return 0 }
        let view = storage.view()
        /* Retired ownership ends the stream; it is never a second data source. */
        if (terminal.isClosed() || consumed >= view.size) { return 0 }
        var want = min(destination.size, view.size - consumed)
        if (want > perRead) { want = perRead }
        for (index in 0..want) { destination[index] = view[consumed + index] }
        consumed += want
        want
    }
}

/* Outbound bytes, capped at 256, and never writable after retirement. */
@When[test]
private class W6RecordingWriter <: DirectWriter {
    private let storage = ByteBuffer()
    private let terminal: W6Terminal
    private let guard: W6Guard

    public prop clock: Clock { get() { SystemClock() } }

    init(terminal!: W6Terminal, guard!: W6Guard) {
        this.terminal = terminal
        this.guard = guard
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        options.checkClock(clock)
        if (terminal.isClosed()) { guard.breach("write after terminal ownership") }
        if (storage.length + source.size > 256) { guard.breach("output exceeds 256 bytes") }
        storage.append(source)
        source.size
    }

    func bytes(): Array<Byte> { storage.toArray() }
}

@When[test]
private class W6Wire {
    let guard = W6Guard()
    let terminal = W6Terminal()
    let reader: W6ScriptedReader
    let writer: W6RecordingWriter

    init(perRead: Int64) {
        reader = W6ScriptedReader(perRead: perRead, terminal: terminal, guard: guard)
        writer = W6RecordingWriter(terminal: terminal, guard: guard)
    }

    func feed(bytes: Array<Byte>): Unit { reader.feed(bytes) }

    func duplex(): HttpDuplex { HttpDuplex(reader, writer, terminal) }
}

/* One masked client frame, as a server endpoint must receive it. */
@When[test]
private func w6MaskedFrame(opcode: Byte, finalFragment: Bool, payload: Array<Byte>,
    mask!: Array<Byte> = [1u8, 2u8, 3u8, 4u8]): Array<Byte> {
    let output = Array<Byte>(2 + mask.size + payload.size, repeat: 0u8)
    output[0] = (if (finalFragment) { 0x80u8 } else { 0u8 }) | opcode
    output[1] = 0x80u8 | UInt8(payload.size)
    for (index in 0..mask.size) { output[2 + index] = mask[index] }
    for (index in 0..payload.size) {
        output[2 + mask.size + index] = payload[index] ^ mask[index % mask.size]
    }
    output
}

@When[test]
private func w6Join(parts: Array<Array<Byte>>): Array<Byte> {
    var size: Int64 = 0
    for (part in parts) { size += part.size }
    let output = Array<Byte>(size, repeat: 0u8)
    var offset: Int64 = 0
    for (part in parts) {
        for (index in 0..part.size) { output[offset + index] = part[index] }
        offset += part.size
    }
    output
}

@When[test]
private func w6Prefix(bytes: Array<Byte>, count: Int64): Array<Byte> {
    let output = Array<Byte>(count, repeat: 0u8)
    for (index in 0..count) { output[index] = bytes[index] }
    output
}

/* Upstream `m8005ExtendedMaskedWebSocketFrame`: a 16-bit length, masked. */
@When[test]
private func w6ExtendedMaskedFrame(opcode: Byte, payload: Array<Byte>): Array<Byte> {
    let mask = [1u8, 2u8, 3u8, 4u8]
    let output = Array<Byte>(8 + payload.size, repeat: 0u8)
    output[0] = 0x80u8 | opcode
    output[1] = 0xfeu8
    output[2] = UInt8((payload.size >> 8) & 0xff)
    output[3] = UInt8(payload.size & 0xff)
    for (index in 0..mask.size) { output[4 + index] = mask[index] }
    for (index in 0..payload.size) { output[8 + index] = payload[index] ^ mask[index % mask.size] }
    output
}

@When[test]
private func w6UnmaskedFrame(opcode: Byte, payload: Array<Byte>): Array<Byte> {
    let output = Array<Byte>(2 + payload.size, repeat: 0u8)
    output[0] = 0x80u8 | opcode
    output[1] = UInt8(payload.size)
    for (index in 0..payload.size) { output[2 + index] = payload[index] }
    output
}

@When[test]
private func w6CloseOutput(code: UInt16): Array<Byte> {
    [0x88u8, 0x02u8, UInt8(code >> 8), UInt8(code & 0xffu16)]
}

/*
 * Row 193. A fragmented text message whose continuation is not valid UTF-8
 * must fail as `InvalidPayload` with close status 1007 at the message boundary:
 * the first, incomplete fragment is delivered and the failing frame is not.
 *
 * The upstream case wrote one masked fragment and one masked continuation to a
 * single transport. Here the same bytes are fed through one read per frame, so
 * the boundary is the frame boundary the reader observes, and the same case is
 * replayed with one byte per read to prove the status does not depend on how
 * the transport split the message. The upstream fixture requires a positive
 * read size, so the "whole segment" schedule is 4096 rather than 0.
 */
@When[test]
@Test
class WebSocketContinuationBoundaryConformanceTest {
    @TestCase
    func invalidContinuationFailsWith1007AtTheMessageBoundary(): Unit {
        for (perRead in [4096i64, 1i64]) {
            let wire = W6Wire(perRead)
            /* One read of the initial fragment, then the failing continuation. */
            wire.feed(w6MaskedFrame(0x01u8, false, [0xe4u8, 0xb8u8]))
            let session = WebSocketSession(wire.duplex(), WebSocketRole.Server, None)
            try {
                let first = session.receive(options: IOOptions())
                @Expect(first.opcode, WebSocketOpcode.Text)
                @Expect(!first.finalFragment)
                @Expect(first.payload, [0xe4u8, 0xb8u8])
                /* The continuation completes a 3-byte sequence with `A`. */
                wire.feed(w6MaskedFrame(0x00u8, true, [b'A']))
                let invalid = @AssertThrows[WebSocketException](
                    session.receive(options: IOOptions()))
                @Expect(invalid.code, WebSocketErrorCode.InvalidPayload)
                @Expect(invalid.closeCode, Some(1007u16))
                @Expect(invalid.cause.isNone())
                @Expect(session.isClosed())
            } finally {
                session.close(options: IOOptions())
            }
            /* The protocol close was written once, with status 1007. */
            @Expect(wire.writer.bytes(), w6CloseOutput(1007u16))
            @Expect(wire.terminal.closeCalls, 1)
            @Expect(wire.terminal.abortCalls, 0)
        }
    }

    @TestCase
    func anEmptyFinalContinuationIsAlsoAPayloadFailure(): Unit {
        /* Upstream corpus: an empty final continuation still leaves the
         * incomplete three-byte sequence open, so the boundary check fires. */
        let wire = W6Wire(4096)
        wire.feed(w6MaskedFrame(0x01u8, false, [0xe4u8, 0xb8u8]))
        let session = WebSocketSession(wire.duplex(), WebSocketRole.Server, None)
        try {
            let first = session.receive(options: IOOptions())
            @Expect(!first.finalFragment)
            wire.feed(w6MaskedFrame(0x00u8, true, []))
            let invalid = @AssertThrows[WebSocketException](
                session.receive(options: IOOptions()))
            @Expect(invalid.code, WebSocketErrorCode.InvalidPayload)
            @Expect(invalid.closeCode, Some(1007u16))
        } finally {
            session.close(options: IOOptions())
        }
        @Expect(wire.writer.bytes(), w6CloseOutput(1007u16))
    }
}

/* One anchor of the upstream corpus: the wire, its frames and its end state. */
@When[test]
private class W6Scenario {
    let wire: Array<Byte>
    let frames: Array<WebSocketFrame>
    let error: WebSocketErrorCode
    let closeCode: ?UInt16
    let output: Array<Byte>
    let abort: Bool

    init(wire: Array<Byte>, frames: Array<WebSocketFrame>, error: WebSocketErrorCode,
        closeCode: ?UInt16, output: Array<Byte>, abort: Bool) {
        this.wire = wire
        this.frames = frames
        this.error = error
        this.closeCode = closeCode
        this.output = output
        this.abort = abort
    }
}

/* What one run over a fixed schedule produced. */
@When[test]
private class W6Outcome {
    let frames: Array<WebSocketFrame>
    let error: WebSocketErrorCode
    let closeCode: ?UInt16
    let causeAbsent: Bool
    let output: Array<Byte>
    let closes: Int64
    let aborts: Int64
    let readCalls: Int64

    init(frames: Array<WebSocketFrame>, error: WebSocketErrorCode, closeCode: ?UInt16,
        causeAbsent: Bool, output: Array<Byte>, closes: Int64, aborts: Int64,
        readCalls: Int64) {
        this.frames = frames
        this.error = error
        this.closeCode = closeCode
        this.causeAbsent = causeAbsent
        this.output = output
        this.closes = closes
        this.aborts = aborts
        this.readCalls = readCalls
    }
}

/*
 * Row 197: one wire, four read splits, identical observable outcome, and a
 * bounded corpus built from the upstream seed 8005.
 *
 * The fixture is the upstream one; only the transport type changed. Inputs are
 * capped at 192 bytes and outputs at 256, the frame and message bounds are 128,
 * and a single reader may never exceed one frame plus eight reads, so a
 * pathological split cannot turn the case into unbounded fuzzing.
 */
@When[test]
@Test
class WebSocketWireMutationConformanceTest {
    @TestCase
    func boundedDeterministicWireMutationsAreSplitInvariantAndFailClosed(): Unit {
        let anchors = w6Corpus()
        let mutations = w6Mutations()
        let schedules = [1i64, 2i64, 7i64, 64i64]
        var executions: Int64 = 0
        var readCalls: Int64 = 0
        var maximumInputBytes: Int64 = 0

        for (scenario in anchors) {
            maximumInputBytes = max(maximumInputBytes, scenario.wire.size)
            var baseline: ?W6Outcome = None<W6Outcome>
            for (maximumRead in schedules) {
                let outcome = w6Run(scenario.wire, maximumRead)
                w6ExpectOutcome(outcome, scenario)
                if (let Some(first) <- baseline) {
                    w6ExpectEquivalent(outcome, first)
                } else {
                    baseline = Some(outcome)
                }
                executions++
                readCalls += outcome.readCalls
            }
        }
        for (wire in mutations) {
            maximumInputBytes = max(maximumInputBytes, wire.size)
            var baseline: ?W6Outcome = None<W6Outcome>
            for (maximumRead in schedules) {
                let outcome = w6Run(wire, maximumRead)
                w6ExpectSafeTermination(outcome)
                if (let Some(first) <- baseline) {
                    w6ExpectEquivalent(outcome, first)
                } else {
                    baseline = Some(outcome)
                }
                executions++
                readCalls += outcome.readCalls
            }
        }
        /* The upstream receipt line, kept so the corpus size stays visible. */
        println("M8005_FUZZ target=websocket seed=8005 anchors=${anchors.size} " +
            "mutations=${mutations.size} schedules=${schedules.size} " +
            "executions=${executions} maxInputBytes=${maximumInputBytes} " +
            "readCalls=${readCalls} decision=PASS")
        @Expect(executions, Int64(anchors.size + mutations.size) * schedules.size)
    }
}

/* Drives one wire to its terminal outcome under a fixed read schedule. */
@When[test]
private func w6Run(wire: Array<Byte>, maximumRead: Int64): W6Outcome {
    let fixture = W6Wire(maximumRead)
    fixture.feed(wire)
    let limits = WebSocketLimits(maximumFrameBytes: 128, maximumMessageBytes: 128,
        ioBufferBytes: 1, closeTimeout: Duration.second)
    let session = WebSocketSession(fixture.duplex(), WebSocketRole.Server, None, limits: limits)
    var frames = ArrayList<WebSocketFrame>()
    var terminal: ?WebSocketException = None<WebSocketException>
    try {
        while (terminal.isNone()) {
            /* The upstream bound: more than 16 delivered frames is a fixture bug. */
            if (frames.size >= 16) {
                throw IllegalStateException("W6 WebSocket frame-count bound exceeded")
            }
            try {
                frames.add(session.receive(options: IOOptions()))
            } catch (error: WebSocketException) {
                terminal = Some(error)
            }
        }
        @Expect(session.isClosed())
        let failure = terminal.getOrThrow()
        /*
         * A breach is sticky at the fixture, so production turning the thrown
         * fixture error into a transport failure cannot hide it.
         */
        fixture.guard.requireClean("run")
        W6Outcome(frames.toArray(), failure.code, failure.closeCode, failure.cause.isNone(),
            fixture.writer.bytes(), fixture.terminal.closeCalls,
            fixture.terminal.abortCalls, fixture.reader.readCalls)
    } finally {
        session.close(options: IOOptions())
        fixture.guard.requireClean("retirement")
    }
}

@When[test]
private func w6ExpectOutcome(actual: W6Outcome, scenario: W6Scenario): Unit {
    w6ExpectSafeTermination(actual)
    w6ExpectFrames(actual.frames, scenario.frames)
    @Expect(actual.error, scenario.error)
    @Expect(actual.closeCode, scenario.closeCode)
    @Expect(actual.output, scenario.output)
    @Expect(actual.aborts, if (scenario.abort) { 1 } else { 0 })
    @Expect(actual.closes, if (scenario.abort) { 0 } else { 1 })
}

@When[test]
private func w6ExpectEquivalent(actual: W6Outcome, baseline: W6Outcome): Unit {
    w6ExpectFrames(actual.frames, baseline.frames)
    @Expect(actual.error, baseline.error)
    @Expect(actual.closeCode, baseline.closeCode)
    @Expect(actual.causeAbsent, baseline.causeAbsent)
    @Expect(actual.output, baseline.output)
    @Expect(actual.closes, baseline.closes)
    @Expect(actual.aborts, baseline.aborts)
}

/* Fail-closed: one terminal action, no borrowed cause on a protocol failure. */
@When[test]
private func w6ExpectSafeTermination(actual: W6Outcome): Unit {
    @Expect(actual.causeAbsent)
    @Expect(actual.closes + actual.aborts, 1)
}

@When[test]
private func w6ExpectFrames(actual: Array<WebSocketFrame>, expected: Array<WebSocketFrame>): Unit {
    @Expect(actual.size, expected.size)
    for (index in 0..expected.size) {
        @Expect(actual[index].opcode, expected[index].opcode)
        @Expect(actual[index].finalFragment, expected[index].finalFragment)
        @Expect(actual[index].payload, expected[index].payload)
    }
}

/* Upstream seed 8005: five seeds, fixed substitution and bit-flip sets. */
@When[test]
private func w6Mutations(): Array<Array<Byte>> {
    let extendedPayload = Array<Byte>(126, repeat: 0x5au8)
    let seeds = [
        w6MaskedFrame(0x01u8, true, "hello".toArray()),
        w6Join([
            w6MaskedFrame(0x01u8, false, [0xe4u8, 0xb8u8]),
            w6MaskedFrame(0x00u8, true, [0xadu8])
        ]),
        w6MaskedFrame(0x09u8, true, "probe".toArray()),
        w6MaskedFrame(0x08u8, true, [0x03u8, 0xe8u8, b'o', b'k']),
        w6ExtendedMaskedFrame(0x02u8, extendedPayload)
    ]
    let replacements = [0u8, 1u8, 0x7fu8, 0x80u8, 0xffu8]
    let bitMasks = [1u8, 2u8, 4u8, 8u8, 0x10u8, 0x20u8, 0x40u8, 0x80u8]
    let mutations = ArrayList<Array<Byte>>()
    for (seed in seeds) {
        for (index in w6MutationPositions(seed.size)) {
            for (replacement in replacements) {
                if (replacement == seed[index]) { continue }
                let substituted = seed.clone()
                substituted[index] = replacement
                mutations.add(substituted)
            }
            for (bitMask in bitMasks) {
                let flipped = seed.clone()
                flipped[index] ^= bitMask
                mutations.add(flipped)
            }
            let removed = Array<Byte>(seed.size - 1, repeat: 0u8)
            var target: Int64 = 0
            for (source in 0..seed.size) {
                if (source == index) { continue }
                removed[target] = seed[source]
                target++
            }
            mutations.add(removed)
            mutations.add(w6Prefix(seed, index))
        }
    }
    mutations.toArray()
}

/* Every byte for short seeds; head, middle and tail for longer ones. */
@When[test]
private func w6MutationPositions(size: Int64): Array<Int64> {
    if (size <= 16) {
        let positions = ArrayList<Int64>()
        for (index in 0..size) { positions.add(index) }
        return positions.toArray()
    }
    [
        0i64, 1i64, 2i64, 3i64, 4i64, 5i64, 6i64, 7i64, 8i64,
        size / 2, size - 2, size - 1
    ]
}

/*
 * The upstream anchor corpus, verbatim: legal messages, every protocol
 * violation with its expected close status, and truncations that fail closed
 * by EOF. `WebSocketLimits(maximumFrameBytes: 128)` makes the extended 126-byte
 * binary frame legal and the aggregate overflow illegal.
 */
@When[test]
private func w6Corpus(): Array<W6Scenario> {
    let protocolOutput = w6CloseOutput(1002u16)
    let invalidPayloadOutput = w6CloseOutput(1007u16)
    let tooLargeOutput = w6CloseOutput(1009u16)
    let textSeed = w6MaskedFrame(0x01u8, true, [b'o', b'k'])

    let maskKeyMutation = textSeed.clone()
    maskKeyMutation[2] = 0u8
    let maskBitMutation = textSeed.clone()
    maskBitMutation[1] &= 0x7fu8
    let rsvMutation = textSeed.clone()
    rsvMutation[0] |= 0x40u8
    let reservedDataOpcode = textSeed.clone()
    reservedDataOpcode[0] = 0x83u8
    let reservedControlOpcode = textSeed.clone()
    reservedControlOpcode[0] = 0x8bu8

    let extendedPayload = Array<Byte>(126, repeat: 0x5au8)
    let extendedFrame = w6ExtendedMaskedFrame(0x02u8, extendedPayload)
    let fragmentedUtf8 = w6MaskedFrame(0x01u8, false, [0xe4u8, 0xb8u8])
    let validUtf8Continuation = w6MaskedFrame(0x00u8, true, [0xadu8])
    let invalidUtf8Continuation = w6MaskedFrame(0x00u8, true, [b'A'])
    let incompleteUtf8Continuation = w6MaskedFrame(0x00u8, true, [])
    let pingPayload = "probe".toArray()
    let pingFrame = w6MaskedFrame(0x09u8, true, pingPayload)
    let closePayload = [0x03u8, 0xe8u8, b'o', b'k']
    let closeFrame = w6MaskedFrame(0x08u8, true, closePayload)
    let firstBoundedFragment = Array<Byte>(100, repeat: 1u8)
    let overflowingFragment = Array<Byte>(40, repeat: 2u8)

    [
        W6Scenario(maskKeyMutation, [WebSocketFrame(WebSocketOpcode.Text, payload: [b'n', b'k'])],
            WebSocketErrorCode.TransportFailure, None<UInt16>, [], true),
        W6Scenario(maskBitMutation, [], WebSocketErrorCode.ProtocolViolation,
            Some(1002u16), protocolOutput, false),
        /* Truncated mask key. */
        W6Scenario([0x81u8, 0x81u8, 1u8, 2u8, 3u8], [], WebSocketErrorCode.TransportFailure,
            None<UInt16>, [], true),
        W6Scenario(rsvMutation, [], WebSocketErrorCode.ProtocolViolation,
            Some(1002u16), protocolOutput, false),
        W6Scenario(reservedDataOpcode, [], WebSocketErrorCode.ProtocolViolation,
            Some(1002u16), protocolOutput, false),
        W6Scenario(reservedControlOpcode, [], WebSocketErrorCode.ProtocolViolation,
            Some(1002u16), protocolOutput, false),
        W6Scenario(extendedFrame, [WebSocketFrame(WebSocketOpcode.Binary, payload: extendedPayload)],
            WebSocketErrorCode.TransportFailure, None<UInt16>, [], true),
        /* Noncanonical 16-bit length. */
        W6Scenario([0x82u8, 0xfeu8, 0x00u8, 0x01u8], [], WebSocketErrorCode.ProtocolViolation,
            Some(1002u16), protocolOutput, false),
        /* Noncanonical 64-bit length. */
        W6Scenario([0x82u8, 0xffu8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0xffu8, 0xffu8], [],
            WebSocketErrorCode.ProtocolViolation, Some(1002u16), protocolOutput, false),
        /* A 64-bit length with its forbidden high bit set. */
        W6Scenario([0x82u8, 0xffu8, 0x80u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8], [],
            WebSocketErrorCode.ProtocolViolation, Some(1002u16), protocolOutput, false),
        /* Canonical 64-bit length above the configured bound. */
        W6Scenario([0x82u8, 0xffu8, 0u8, 0u8, 0u8, 0u8, 0u8, 1u8, 0u8, 0u8], [],
            WebSocketErrorCode.MessageTooLarge, Some(1009u16), tooLargeOutput, false),
        W6Scenario(pingFrame, [WebSocketFrame(WebSocketOpcode.Ping, payload: pingPayload)],
            WebSocketErrorCode.TransportFailure, None<UInt16>,
            w6UnmaskedFrame(0x0au8, pingPayload), true),
        W6Scenario(w6MaskedFrame(0x09u8, false, [b'x']), [],
            WebSocketErrorCode.ProtocolViolation, Some(1002u16), protocolOutput, false),
        /* Oversized Ping. */
        W6Scenario([0x89u8, 0xfeu8, 0x00u8, 0x7eu8], [], WebSocketErrorCode.ProtocolViolation,
            Some(1002u16), protocolOutput, false),
        W6Scenario(w6Join([fragmentedUtf8, validUtf8Continuation]), [
            WebSocketFrame(WebSocketOpcode.Text, payload: [0xe4u8, 0xb8u8], finalFragment: false),
            WebSocketFrame(WebSocketOpcode.Continuation, payload: [0xadu8])
        ], WebSocketErrorCode.TransportFailure, None<UInt16>, [], true),
        W6Scenario(w6Join([fragmentedUtf8, invalidUtf8Continuation]), [
            WebSocketFrame(WebSocketOpcode.Text, payload: [0xe4u8, 0xb8u8], finalFragment: false)
        ], WebSocketErrorCode.InvalidPayload, Some(1007u16), invalidPayloadOutput, false),
        W6Scenario(w6Join([fragmentedUtf8, incompleteUtf8Continuation]), [
            WebSocketFrame(WebSocketOpcode.Text, payload: [0xe4u8, 0xb8u8], finalFragment: false)
        ], WebSocketErrorCode.InvalidPayload, Some(1007u16), invalidPayloadOutput, false),
        /* Continuation without an active message. */
        W6Scenario(w6MaskedFrame(0x00u8, true, [b'x']), [], WebSocketErrorCode.ProtocolViolation,
            Some(1002u16), protocolOutput, false),
        W6Scenario(closeFrame, [WebSocketFrame(WebSocketOpcode.Close, payload: closePayload)],
            WebSocketErrorCode.Closed, None<UInt16>,
            w6UnmaskedFrame(0x08u8, closePayload), false),
        /* Incomplete close status. */
        W6Scenario(w6MaskedFrame(0x08u8, true, [0x03u8]), [], WebSocketErrorCode.ProtocolViolation,
            Some(1002u16), protocolOutput, false),
        /* Reserved close status. */
        W6Scenario(w6MaskedFrame(0x08u8, true, [0x03u8, 0xedu8]), [],
            WebSocketErrorCode.ProtocolViolation, Some(1002u16), protocolOutput, false),
        /* Invalid UTF-8 in the close reason. */
        W6Scenario(w6MaskedFrame(0x08u8, true, [0x03u8, 0xe8u8, 0xffu8]), [],
            WebSocketErrorCode.InvalidPayload, Some(1007u16), invalidPayloadOutput, false),
        /* Fragmented message exceeds the aggregate byte bound. */
        W6Scenario(w6Join([
            w6MaskedFrame(0x02u8, false, firstBoundedFragment),
            w6MaskedFrame(0x00u8, true, overflowingFragment)
        ]), [WebSocketFrame(WebSocketOpcode.Binary, payload: firstBoundedFragment,
            finalFragment: false)], WebSocketErrorCode.MessageTooLarge, Some(1009u16),
            tooLargeOutput, false),
        /* Truncated header. */
        W6Scenario([0x81u8], [], WebSocketErrorCode.TransportFailure, None<UInt16>, [], true),
        /* Truncated 16-bit length. */
        W6Scenario([0x82u8, 0xfeu8, 0x00u8], [], WebSocketErrorCode.TransportFailure,
            None<UInt16>, [], true),
        /* Truncated 64-bit length. */
        W6Scenario([0x82u8, 0xffu8, 0u8, 0u8, 0u8, 0u8], [], WebSocketErrorCode.TransportFailure,
            None<UInt16>, [], true),
        W6Scenario(w6Prefix(w6MaskedFrame(0x02u8, true, [1u8, 2u8, 3u8]), 8), [],
            WebSocketErrorCode.TransportFailure, None<UInt16>, [], true)
    ]
}
