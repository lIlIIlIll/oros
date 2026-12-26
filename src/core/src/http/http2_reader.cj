/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/reader_loop.cj, under Apache-2.0. Modified for Oros: final
 * package `oros.http`; the duplex transport becomes the public `DirectReader`
 * plus `IOOptions`; the handler interface is the connection's own dispatch
 * callback; and termination fan-out uses `oros.http.h2`'s stream termination
 * registry rather than the reader-loop copy.
 *
 * Exactly one reader may be claimed per connection. Every decoded frame is
 * delivered on the claiming task, in wire order. EOF, a read error, an invalid
 * transport progress report or a handler failure terminates the connection and
 * wakes every registered stream exactly once.
 */
package oros.http

import std.sync.Monitor
import oros.http.h2.{Http2ConnectionCompletion, Http2ConnectionReceiveResult, Http2ConnectionStateMachine,
    Http2DataClaim, Http2ErrorCode, Http2ErrorScope, Http2Frame, Http2FrameParser, Http2Limits,
    Http2ProtocolException, Http2ReceiveAdmission, Http2StreamId, Http2StreamTerminationRegistry, http2ClientPreface}
import oros.io.{DirectReader, IOFailureReason, IOErrorKind, IOException, IOOptions}
import oros.time.Clock

/** Serialized consumer for decoded inbound frames and connection responses. */
public interface Http2InboundFrameHandler {
    func handleFrame(frame: Http2Frame, result: Http2ConnectionReceiveResult): Unit
    func readerTerminated(completion: Http2ConnectionCompletion, terminalGoAway: ?Http2Frame): Unit
}

/**
 * The single inbound reader for one HTTP/2 connection.
 *
 * The caller supplies the task this runs on; nothing here spawns a reader. A
 * client connection starts by writing its preface, so its reader expects the
 * peer's SETTINGS first; a server connection first consumes the client magic.
 */
public class Http2ConnectionReader {
    private let reader: DirectReader
    private let machine: Http2ConnectionStateMachine
    private let handler: Http2InboundFrameHandler
    private let parser: Http2FrameParser
    private let terminations: Http2StreamTerminationRegistry
    private let lifecycle = Monitor()
    private var claimed = false
    private var running = false
    // A client never receives the client magic, so it starts already consumed;
    // only a server consumes the peer's 24-byte preface.
    private var prefaceConsumed: Int64
    private let readSize: Int64

    public prop isRunning: Bool { get() { synchronized(lifecycle) { running } } }
    public prop clock: Clock { get() { reader.clock } }

    internal init(
        reader: DirectReader,
        machine: Http2ConnectionStateMachine,
        handler: Http2InboundFrameHandler,
        terminations: Http2StreamTerminationRegistry,
        limits!: Http2Limits = Http2Limits(),
        admission!: ?Http2ReceiveAdmission = None<Http2ReceiveAdmission>,
        readSize!: Int64 = 16384
    ) {
        if (readSize <= 0) { throw IllegalArgumentException("HTTP/2 read size must be positive") }
        this.reader = reader
        this.machine = machine
        this.handler = handler
        this.terminations = terminations
        this.readSize = readSize
        parser = Http2FrameParser(limits, admission)
        // `peerPrefaceComplete` is true from construction for a client, which
        // never receives the magic.
        prefaceConsumed = if (machine.peerPrefaceComplete) { http2ClientPreface().size } else { 0 }
    }

    /**
     * Consumes input until the connection ends. Returns the retained completion
     * so a caller can distinguish a graceful close from a failure.
     */
    public func run(options!: IOOptions): Http2ConnectionCompletion {
        runOwned(options, { => false })
    }

    internal func runOwned(options: IOOptions, endingReadLocally: () -> Bool,
        receive!: ?(Http2Frame) -> Http2ConnectionReceiveResult = None,
        onReadFailure!: ?(IOException) -> Unit = None): Http2ConnectionCompletion {
        synchronized(lifecycle) {
            if (claimed) { throw IllegalStateException("HTTP/2 connection already has a reader loop") }
            claimed = true
            running = true
        }
        var completion = Http2ConnectionCompletion(
            Http2ErrorCode.NoError, "HTTP/2 reader stopped"
        )
        try {
            completion = readLoop(options, endingReadLocally, receive.getOrDefault({ => machine.receive }),
                onReadFailure)
        } catch (error: Http2ProtocolException) {
            machine.failConnection(error.code, error.message)
            completion = machine.completion.getOrThrow()
        } catch (error: Exception) {
            machine.failConnection(Http2ErrorCode.InternalError, error.message)
            completion = machine.completion.getOrDefault({
                => Http2ConnectionCompletion(Http2ErrorCode.InternalError, error.message)
            })
        } finally {
            parser.releasePartialFrame()
            synchronized(lifecycle) { running = false }
            machine.finish(
                code: completion.code, reason: completion.reason
            )
            let retained = machine.completion.getOrThrow()
            let terminal = machine.takeTerminalGoAway()
            let _ = terminations.terminate(retained)
            try {
                handler.readerTerminated(retained, terminal)
            } catch (_: Exception) {}
        }
        completion
    }

    private func readLoop(options: IOOptions, endingReadLocally: () -> Bool,
        receive: (Http2Frame) -> Http2ConnectionReceiveResult,
        onReadFailure: ?(IOException) -> Unit): Http2ConnectionCompletion {
        let buffer = Array<Byte>(readSize, repeat: 0u8)
        while (true) {
            options.checkClock(reader.clock)
            let count = try { reader.read(buffer, options: options) }
                catch (failure: IOException) {
                    if (failure.kind == IOErrorKind.Closed && failure.transferred == 0 &&
                        failure.failureReason == Some(IOFailureReason.LocalReadRetired) && endingReadLocally()) {
                        return Http2ConnectionCompletion(Http2ErrorCode.NoError, "HTTP/2 transport closed locally")
                    }
                    if (let Some(record) <- onReadFailure) { record(failure) }
                    throw failure
                }
            if (count < 0 || count > buffer.size) {
                throw IOException(IOErrorKind.Faulted, "HTTP/2 transport returned invalid read progress")
            }
            if (count == 0) {
                if (parser.hasIncompleteFrame() || !machine.inputAtBoundary()) {
                    throw Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection,
                        "EOF during HTTP/2 preface, frame or header block")
                }
                break
            }
            var offset: Int64 = 0
            if (prefaceConsumed < http2ClientPreface().size) {
                let prefix = buffer[0..count]
                let consumed = machine.acceptClientPreface(prefix)
                prefaceConsumed += consumed
                offset = consumed
            }
            if (offset < count) {
                parser.consume(buffer, offset, count, { frame =>
                    try { handler.handleFrame(frame, receive(frame)) }
                    finally { frame.releaseUnclaimedDataClaim() }
                })
            }
        }
        Http2ConnectionCompletion(Http2ErrorCode.NoError, "HTTP/2 peer closed the connection")
    }
}

/** Bridges reader callbacks to the connection without exposing them publicly. */
class InboundHandler <: Http2InboundFrameHandler & Http2ReceiveAdmission {
    private let connection: Http2Connection
    private var readFailure: ?IOException = None

    init(connection: Http2Connection) { this.connection = connection }

    public func tryAdmitData(id: Http2StreamId, bytes: UInt64): ?Http2DataClaim {
        connection.admitReceivedData(id, bytes)
    }

    public func handleFrame(frame: Http2Frame, result: Http2ConnectionReceiveResult): Unit {
        connection.dispatch(frame, result)
    }

    func recordReadFailure(failure: IOException): Unit { readFailure = Some(failure) }

    public func readerTerminated(
        completion: Http2ConnectionCompletion,
        terminalGoAway: ?Http2Frame
    ): Unit {
        connection.onReaderTerminated(completion, terminalGoAway, readFailure)
    }
}
