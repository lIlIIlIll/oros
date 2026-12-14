/* Adapted from Wirestack src/sse/writer.cj at d496a242fec98cc3271f8f71b5a79a3aba60feea
 * (Apache-2.0). Oros's managed pipe, not the protocol, owns queued bytes,
 * backpressure, deadlines and byte consumption. */
package oros.http.sse

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, CancellationToken, TaskScope}
import oros.http.{Http1MessageBody, Http1Release, Http1ServerConnection, Http1ServerResponse,
    Http2Connection, Http2Stream, HttpAssemblyErrorCode, HttpAssemblyException, HttpHeaders, HttpHeadersBuilder,
    sendHttp2StreamingResponse}
import oros.io.{DirectPipeReader, DirectPipeWriter, DirectReader, IOFailureReason, IOErrorKind, IOException, IOOptions,
    pipeDirectOnClock}
import oros.time.{Clock, MonotonicInstant, SystemClock}
import std.sync.Monitor
import std.collection.ArrayList

/** A bounded, single-producer SSE body with one Direct reader. Operations run
 * in an Oros task scope; construction never starts a task or captures one. */
public class SseWriter <: DirectReader {
    private let input: DirectPipeReader
    private let output: DirectPipeWriter
    private let encoder: SseEncoder
    private let lifetimeToken: ?CancellationToken
    private let lifetimeDeadline: ?MonotonicInstant
    private let gate = Monitor()
    private var producer: ?Thread = None
    private var reader: ?Thread = None
    private var serving = false
    private var servingStop: ?CancellationSource = None
    private var completed = false
    private var closed = false
    private var releasing: ?Thread = None
    private var released = false
    private var readCleanup: ?SseEndpointFault = None
    private var writeCleanup: ?SseEndpointFault = None

    /** Fixed capacity of the body queue in bytes. */
    public let maximumBufferBytes: Int64

    public init(maximumBufferBytes!: Int64 = 64 * 1024, limits!: SseLimits = SseLimits(),
        clock!: Clock = SystemClock(), lifetimeToken!: ?CancellationToken = None,
        lifetimeDeadline!: ?MonotonicInstant = None) {
        if (maximumBufferBytes < 1 || maximumBufferBytes > 1024 * 1024) {
            throw IllegalArgumentException("SSE writer capacity must be from 1 through 1048576 bytes")
        }
        IOOptions(deadline: lifetimeDeadline).checkClock(clock)
        let (read, write) = pipeDirectOnClock(maximumBufferBytes, clock)
        input = read
        output = write
        encoder = SseEncoder(limits: limits)
        this.maximumBufferBytes = maximumBufferBytes
        this.lifetimeToken = lifetimeToken
        this.lifetimeDeadline = lifetimeDeadline
    }

    public prop clock: Clock { get() { output.clock } }
    public prop queuedBytes: Int64 { get() { output.queuedBytes } }
    public func isClosed(): Bool { synchronized(gate) { closed } }

    public func write(event: SseEvent, options!: IOOptions = IOOptions(), retryMilliseconds!: ?UInt64 = None): Unit {
        produce({ => encoder.encode(event, retryMilliseconds: retryMilliseconds) }, options)
    }

    public func comment(value: String, options!: IOOptions = IOOptions()): Unit {
        produce({ => encoder.comment(value) }, options)
    }

    /** Wait for already-published bytes to be consumed, not merely visible. */
    public func flush(options!: IOOptions = IOOptions()): Unit {
        runProducer(options, { child => output.awaitConsumed(options: child) }, drain: true)
    }

    /** Stops publication without waiting for the reader. Queued bytes precede EOF. */
    public func complete(options!: IOOptions = IOOptions()): Unit {
        if (synchronized(gate) { completed || closed }) { return }
        runProducer(options, finishOutput, completing: true)
    }

    private func finishOutput(options: IOOptions): Unit {
        try { output.shutdownWrite(options: options) }
        catch (error: IOException) { throw error }
        catch (error: Exception) {
            abortEndpoints()
            throw error
        } catch (error: Error) {
            abortEndpoints()
            throw error
        }
        synchronized(gate) { if (!closed) { completed = true } }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        readBody(destination, options, fromResponse: false)
    }

    private func readFromResponse(destination: Array<Byte>, options: IOOptions): Int64 {
        readBody(destination, options, fromResponse: true)
    }

    private func readBody(destination: Array<Byte>, options: IOOptions, fromResponse!: Bool): Int64 {
        let bounded = prepare(options)
        synchronized(gate) {
            requireOpen()
            if (serving && !fromResponse) {
                throw SseException(SseErrorCode.ConcurrentOperation, "HTTP owns this SSE body's reader")
            }
            if (reader.isSome()) { throw SseException(SseErrorCode.ConcurrentOperation, "SSE reader is active") }
            reader = Some(Thread.currentThread)
        }
        try { withLifetime(bounded, { child => input.read(destination, options: child) }) }
        catch (error: IOException) {
            failWithStopPolicy(error)
        } catch (error: Exception) {
            abortEndpoints()
            throw error
        } catch (error: Error) {
            abortEndpoints()
            throw error
        } finally { leave(reading: true) }
    }

    /**
     * Serves a final HTTP/1.1 SSE response once, owning the body (not the
     * connection). After claiming, retires the body even on HEAD or a
     * preflight refusal. The HTTP layer independently owns connection reuse.
     */
    public func sendHttp1Response(connection: Http1ServerConnection, headers!: HttpHeaders = HttpHeaders(),
        options!: IOOptions = IOOptions()): Http1Release {
        options.checkClock(clock)
        requireScope()
        claimResponse(None)
        try {
            let result = try {
                let response = Http1ServerResponse(200, reason: "OK", headers: sseResponseHeaders(headers),
                    body: Some(Http1MessageBody(None<Int64>, { => SseResponseReader(clock, readFromResponse) })))
                beforeHttp1Send()
                /* A close that already won cannot start a response, even for HEAD.
                 * After this authorization, close still owns only the body. */
                synchronized(gate) { requireOpen() }
                connection.sendResponse(response, options: options)
            } catch (error: Exception) {
                closeAfterSendFailure()
                throw error
            } catch (error: Error) {
                closeAfterSendFailure()
                throw error
            }
            close()
            return result
        } finally { synchronized(gate) { serving = false } }
    }

    /** Serve on a claimed HTTP/2 stream after its request body has drained.
     * Completion waits for the real END_STREAM. Cancellation or failure
     * retires only that response stream, never the shared connection. */
    public func sendHttp2Response(connection: Http2Connection, stream: Http2Stream,
        headers!: HttpHeaders = HttpHeaders(), options!: IOOptions = IOOptions()): Unit {
        let bounded = prepare(options)
        bounded.checkClock(connection.clock)
        let stop = CancellationSource()
        claimResponse(Some(stop))
        try {
            try {
                let fields = ArrayList<(String, String)>()
                for (entry in sseResponseHeaders(headers).entries) { fields.add((entry.name.toAsciiLower(), entry.value)) }
                let body = SseResponseReader(clock, readFromResponse)
                withLifetime(bounded, { effective =>
                    effective.withAdditionalCancellation(stop.token, { active =>
                        sendHttp2StreamingResponse(connection, stream, 200, body, fields: fields.toArray(), options: active)
                    })
                })
            } catch (failure: Exception) { closeAfterSendFailure(); throw failure }
              catch (failure: Error) { closeAfterSendFailure(); throw failure }
            close()
        } finally {
            synchronized(gate) { serving = false; servingStop = None }
        }
    }

    private func claimResponse(stop: ?CancellationSource): Unit {
        synchronized(gate) {
            requireOpen()
            if (serving || reader.isSome() || isOwner(producer, Thread.currentThread)) {
                throw SseException(SseErrorCode.ConcurrentOperation, "SSE body already has a reader or active caller")
            }
            serving = true
            servingStop = stop
        }
    }

    private func sseResponseHeaders(headers: HttpHeaders): HttpHeaders {
        if (headers.contains("content-type")) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader, "SSE sets its own Content-Type")
        }
        let builder = HttpHeadersBuilder()
        builder.add("Content-Type", "text/event-stream")
        for (entry in headers.entries) { builder.add(entry.name, entry.value) }
        builder.build()
    }

    private func closeAfterSendFailure(): Unit {
        /* close() also records endpoint cleanup faults for an explicit join.
         * They never replace the existing HTTP or body failure. */
        try { close() } catch (_: Exception) {} catch (_: Error) {}
    }

    private func failWithStopPolicy(error: IOException): Nothing {
        if (requiresRetirement(error)) { abortEndpoints() }
        throw publicFailure(error)
    }

    private func requiresRetirement(error: IOException): Bool {
        if (error.kind == IOErrorKind.Closed) { return false }
        if (error.kind == IOErrorKind.Cancelled) {
            if (let Some(token) <- lifetimeToken) { return token.isCancellationRequested }
            return false
        }
        if (error.kind == IOErrorKind.TimedOut) {
            if (let Some(due) <- lifetimeDeadline) {
                /* Observation cannot replace the failure that already won. */
                try { return due <= clock.now() }
                catch (_: Exception) { return false } catch (_: Error) { return false }
            }
            return false
        }
        true
    }

    /** Aborts both endpoints and joins their active producer/reader calls, not TCP writes. */
    public func close(): Unit {
        requireScope()
        let thread = Thread.currentThread
        synchronized(gate) {
            if (isOwner(reader, thread) || isOwner(producer, thread) || isOwner(releasing, thread)) {
                throw SseException(SseErrorCode.ConcurrentOperation, "SSE callback cannot close its own producer")
            }
        }
        abortEndpoints()
        let fault = synchronized(gate) {
            while (reader.isSome() || producer.isSome()) { gate.wait() }
            if (readCleanup.isSome()) { readCleanup } else { writeCleanup }
        }
        if (let Some(failure) <- fault) { failure.raise() }
    }

    private func produce(encode: () -> Array<Byte>, options: IOOptions): Unit {
        runProducer(options, { child => publishWire(ByteView(encode()), child) })
    }

    private func runProducer(options: IOOptions, action: (IOOptions) -> Unit, drain!: Bool = false,
        completing!: Bool = false): Unit {
        let bounded = prepare(options)
        if (!beginProducer(drain)) {
            /* No slot was acquired. The caller's bounded stop still decides
             * before a closed-body refusal, as in the producer contract. */
            if (!completing) { withLifetime<Unit>(bounded, { _ => throw IOException(IOErrorKind.Closed, 0) }) }
            return
        }
        try { withLifetime(bounded, action) }
        catch (error: IOException) { failWithStopPolicy(error) }
        finally { leave(reading: false) }
    }

    private func publishWire(packet: ByteView, options: IOOptions): Unit {
        /* Keep this event's own progress even when a later pipe call raises
         * a program error instead of an IOException. */
        var accepted: Int64 = 0
        try {
            while (accepted < packet.size) {
                let suffix = packet.slice(accepted, packet.size - accepted)
                accepted += output.write(suffix, options: options)
            }
        } catch (error: IOException) {
            let total = accepted + error.transferred
            if (total > 0) { beforeFailedWriteAbort(); abortEndpoints() }
            let cause = if (total == error.transferred) { error } else { error.rebasedTransfer(total) }
            throw cause
        } catch (error: Exception) {
            if (accepted > 0) { beforeFailedWriteAbort(); abortEndpoints() }
            throw error
        } catch (error: Error) {
            if (accepted > 0) { beforeFailedWriteAbort(); abortEndpoints() }
            throw error
        }
    }

    private func prepare(options: IOOptions): IOOptions {
        options.checkClock(clock)
        requireScope()
        if (let Some(due) <- lifetimeDeadline) { return options.withEarlierDeadline(due) }
        options
    }

    private func withLifetime<T>(options: IOOptions, call: (IOOptions) -> T): T {
        let active = { child: IOOptions => child.checkActive(clock); call(child) }
        if (let Some(token) <- lifetimeToken) { return options.withAdditionalCancellation(token, active) }
        active(options)
    }

    private func requireScope(): Unit {
        if (TaskScope.current().isNone()) { throw IllegalStateException("No registered Oros task scope") }
    }

    private func requireOpen(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func beginProducer(drain: Bool): Bool {
        synchronized(gate) {
            if (closed || (!drain && completed)) { return false }
            if (producer.isSome()) { throw SseException(SseErrorCode.ConcurrentOperation, "SSE producer is active") }
            producer = Some(Thread.currentThread)
            true
        }
    }

    private func isOwner(owner: ?Thread, current: Thread): Bool {
        if (let Some(thread) <- owner) { return thread.id == current.id }
        false
    }

    private func leave(reading!: Bool): Unit {
        try { if (!reading) { beforeProducerLeave() } } finally {
            synchronized(gate) {
                if (reading) { reader = None } else { producer = None }
                gate.notifyAll()
            }
        }
    }

    /* A reported Cancelled/TimedOut has already won in the pipe. Only the
     * private pair's peer-discard BrokenPipe projects to this body's Closed. */
    private func publicFailure(error: IOException): IOException {
        if (error.failureReason != Some(IOFailureReason.PipeReadAbandoned)) { return error }
        IOException(IOErrorKind.Closed, error.transferred, nativeStatus: error.nativeStatus, causes: [error])
    }

    private func abortEndpoints(): Unit {
        let stop = synchronized(gate) {
            if (released) { return }
            if (releasing.isSome()) {
                if (isOwner(releasing, Thread.currentThread)) {
                    throw SseException(SseErrorCode.ConcurrentOperation, "SSE release cannot wait for itself")
                }
                beforeEndpointJoin()
                while (!released) { gate.wait() }
                return
            }
            closed = true
            releasing = Some(Thread.currentThread)
            servingStop
        }
        var first: ?SseEndpointFault = None
        var second: ?SseEndpointFault = None
        try {
            try { if (let Some(cancel) <- stop) { cancel.cancel() } }
            catch (fault: Exception) { first = Some(SseEndpointFault.Failed(fault)) }
            catch (fault: Error) { first = Some(SseEndpointFault.Raised(fault)) }
            try { input.abort(); afterReadAbort() }
            catch (fault: Exception) { if (first.isNone()) { first = Some(SseEndpointFault.Failed(fault)) } }
            catch (fault: Error) { if (first.isNone()) { first = Some(SseEndpointFault.Raised(fault)) } }
            try { output.abort(); afterWriteAbort() }
            catch (fault: Exception) { second = Some(SseEndpointFault.Failed(fault)) }
            catch (fault: Error) { second = Some(SseEndpointFault.Raised(fault)) }
            beforeEndpointPublish()
        } finally {
            /* Publish both endpoint fates before anyone waits on call owners. */
            synchronized(gate) {
                readCleanup = first
                writeCleanup = second
                releasing = None
                released = true
                gate.notifyAll()
            }
        }
    }

    @When[!test]
    private func beforeFailedWriteAbort(): Unit { () }
    @When[!test]
    private func beforeEndpointJoin(): Unit { () }
    @When[!test]
    private func beforeEndpointPublish(): Unit { () }
    @When[!test]
    private func beforeProducerLeave(): Unit { () }
    @When[!test]
    private func afterReadAbort(): Unit { () }
    @When[!test]
    private func afterWriteAbort(): Unit { () }
    @When[!test]
    private func beforeHttp1Send(): Unit { () }

    @When[test]
    var writeFailureBoundary: () -> Unit = { => () }
    @When[test]
    var endpointJoinBoundary: () -> Unit = { => () }
    @When[test]
    var endpointPublishBoundary: () -> Unit = { => () }
    @When[test]
    var producerLeaveBoundary: () -> Unit = { => () }
    @When[test]
    var readAbortBoundary: () -> Unit = { => () }
    @When[test]
    var writeAbortBoundary: () -> Unit = { => () }
    @When[test]
    var http1SendBoundary: () -> Unit = { => () }

    @When[test]
    private func beforeFailedWriteAbort(): Unit { writeFailureBoundary() }
    @When[test]
    private func beforeEndpointJoin(): Unit { endpointJoinBoundary() }
    @When[test]
    private func beforeEndpointPublish(): Unit { endpointPublishBoundary() }
    @When[test]
    private func beforeProducerLeave(): Unit { producerLeaveBoundary() }
    @When[test]
    private func afterReadAbort(): Unit { readAbortBoundary() }
    @When[test]
    private func afterWriteAbort(): Unit { writeAbortBoundary() }
    @When[test]
    private func beforeHttp1Send(): Unit { http1SendBoundary() }
}

/* Only the HTTP body opener obtains this reader. Knowing the thread that
 * serves the response cannot grant an application callback the body lease. */
private class SseResponseReader <: DirectReader {
    private let timeSource: Clock
    private let pull: (Array<Byte>, IOOptions) -> Int64

    init(clock: Clock, pull: (Array<Byte>, IOOptions) -> Int64) {
        timeSource = clock
        this.pull = pull
    }

    public prop clock: Clock { get() { timeSource } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        pull(destination, options)
    }
}

private enum SseEndpointFault {
    | Failed(Exception)
    | Raised(Error)

    func raise(): Nothing {
        match (this) {
            case Failed(fault) => throw fault
            case Raised(fault) => throw fault
        }
    }
}
