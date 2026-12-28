/*
 * Opt-in functional workload for the Wirestack M6-020 `streams_1/10/100`
 * shapes and its required HTTP/1 ownership control. The upstream harness is
 * `src/internal/http1/http2_benchmark_harness_test.cj` at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea; this is an independent Oros
 * implementation, not that harness.
 *
 * Staging: this source is not compiled in place. `bench/http_core/run.py`
 * copies it, `memory_duplex.cj` and `streaming_h1.cj` into a frozen tree as
 * `src/core/src/http/{multiplex_h2,memory_duplex,streaming_h1}_test.cj` and builds
 * that tree, because `@When[test]` declarations are only emitted for
 * `*_test.cj` inputs. It is not part of the ordinary Daily test inputs, and at
 * run time every case is inert unless `OROS_HTTP_BENCH=1`.
 *
 * Transport: `benchmarkMemoryDuplex(capacity: Int64, maximumWrite: Int64)` from
 * `bench/http_core/memory_duplex.cj`, which returns the left/client and
 * right/server `HttpDuplex` over two bounded pipes. This workload uses that
 * fixture as-is and adds no second transport. The fixture owns both terminals;
 * HTTP receives the duplex as `Borrowed`, and this workload retires the
 * terminals it still owns outside every measured span.
 *
 * Accounting: the connection's write scheduler, flow controller and stream
 * registry are each one per connection, and `Http2Stream` already carries the
 * first two as internal package capabilities. `Http2WorkEnd` reads the real
 * queue high-water, retained flow permits, stall count, registry depth and
 * retained receive bytes through those owners, so no production accessor is
 * added, `http2_connection.cj` stays untouched, and no transport write or FD
 * sample is used as a substitute. Queued writes are asserted only after the
 * writer's drain fence, because a drained body can still leave one connection
 * WINDOW_UPDATE queued.
 *
 * One connection per pass over a 4 MiB per-direction duplex with a 4 KiB
 * maximum write.
 *
 * Per pass: 2 warm-up + 20 measured batches (`OROS_HTTP_BENCH_ROUNDS` scales
 * the measured count for a smoke run only), each batch opening `concurrency`
 * real requests `GET https://benchmark.test/<round>/<index>`; the peer receives
 * the whole batch before replying in reverse arrival order with `200` and the
 * path as the body. Per-request latency runs from task entry through body drain
 * and stream release; batch duration is measured separately. Expected
 * path-byte totals are 92 / 920 / 11,000 for 20 measured rounds.
 *
 * Control: one batch of 100 simultaneous HTTP/1 GETs, each on its own 64 KiB
 * duplex, one empty `200` per owner, checksum 20,000; 100 actual protocol
 * owners against 1 HTTP/2 connection. The ratio (0.01 against the 0.25 limit)
 * is asserted in integer arithmetic. No timing threshold is applied anywhere.
 *
 * This file makes no local performance claim. Its records carry raw latencies,
 * batch durations and occupancy; process isolation, forward/reverse pass
 * ordering and evidence retention belong to the runner that invokes it.
 */

package oros.http

@When[test]
import std.collection.ArrayList
@When[test]
import std.convert.Parsable
@When[test]
import std.core.Duration
@When[test]
import std.env.getVariable
@When[test]
import std.sync.{Condition, Mutex}
@When[test]
import std.time.MonoTime
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*
@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, CancellationToken, ScopeTask, spawnScoped}
@When[test]
import oros.http.h2.{
    HpackDecoder,
    HpackEncoder,
    HpackFieldEncoding,
    HpackHeaderField,
    Http2ConnectionReceiveResult,
    Http2ConnectionRole,
    Http2ConnectionStateMachine,
    Http2Frame,
    Http2FrameHeader,
    Http2FrameParser,
    Http2FrameType,
    Http2Flags,
    Http2HeaderBlock,
    Http2Limits,
    Http2Setting,
    Http2SettingId,
    Http2StreamId,
    http2ClientPreface,
    serializeHttp2Frame
}
@When[test]
import oros.io.{DirectReader, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.Clock

@When[test]
private let MultiplexWarmupRounds: Int64 = 2
@When[test]
private let MultiplexDefaultMeasuredRounds: Int64 = 20
@When[test]
private let MultiplexDuplexCapacity: Int64 = 4 * 1024 * 1024
@When[test]
private let MultiplexMaximumWrite: Int64 = 4096
@When[test]
private let MultiplexLocalStreamCap: UInt32 = 100u32
@When[test]
private let MultiplexControlConnections: Int64 = 100
@When[test]
let MultiplexControlCapacity: Int64 = 64 * 1024
@When[test]
let MultiplexControlMaximumWrite: Int64 = 16 * 1024
@When[test]
private let MultiplexPeerReadBuffer: Int64 = 16 * 1024
/* Liveness bound for one batch settling: a bound, never a pass threshold. */
@When[test]
let MultiplexBatchSettleBudget: Duration = Duration.second * 10
/* One HTTP/2 connection for 100 owners is 1/4 of the largest accepted ratio. */
@When[test]
private let MultiplexH2Connections: Int64 = 1
@When[test]
private let MultiplexRatioDenominator: Int64 = 4
/* The writer bounds the runner classifies against, not ours to change. */
@When[test]
private let MultiplexMaximumPendingWrites: Int64 = 256
@When[test]
private let MultiplexMaximumPendingWriteBytes: UInt64 = 1048576u64

/* One measured request: latency from task entry through body drain and stream
 * release, plus the path bytes it actually drained. Status is asserted at the
 * response head and is not retained twice. */
@When[test]
class MultiplexSample {
    let latencyNs: Int64
    let pathBytes: Int64

    init(latencyNs: Int64, pathBytes: Int64) {
        this.latencyNs = latencyNs
        this.pathBytes = pathBytes
    }
}

/* The measured group of one pass: raw per-request latencies and per-batch
 * durations, kept together because they are reported together. */
@When[test]
private class MultiplexMeasured {
    let samples: Array<MultiplexSample>
    let batchDurations: Array<Int64>
    let durationNs: Int64

    init(samples: Array<MultiplexSample>, batchDurations: Array<Int64>, durationNs: Int64) {
        this.samples = samples
        this.batchDurations = batchDurations
        this.durationNs = durationNs
    }

    /* Latencies alone, for the one record formatter. */
    func latencies(): Array<Int64> {
        let values = ArrayList<Int64>()
        for (sample in samples) { values.add(sample.latencyNs) }
        values.toArray()
    }
}

/*
 * Work-end occupancy snapshot read from a stream's own connection-scoped
 * owners. `Http2Stream.writer`, `.flow` and `.connection` are one-per-connection
 * internal capabilities in this package, and `streamRegistryCountForTest` is the
 * connection's already-declared test accessor, so this reads the real scheduler,
 * flow and registry state without widening any production surface.
 *
 * Why these three sources and not one: `flow.activeStreamCount` counts flow
 * entries, which `FlowController.close()` also clears, so it cannot witness the
 * stream registry or retained receive bytes on its own. `bufferedReceiveBytes`
 * is the connection-wide retained-receive total, and the registry count is the
 * logical stream table. Queued writes are deliberately NOT sampled here: a
 * delivered body can still leave one connection `WINDOW_UPDATE` queued, so a
 * zero there is only meaningful after the writer's drain fence.
 */
@When[test]
class Http2WorkEnd {
    let maximumPendingWrites: Int64
    let maximumPendingWriteBytes: UInt64
    let pendingFlowPermits: Int64
    let flowControlStalls: Int64
    let activeStreams: Int64
    let registryStreams: Int64
    let bufferedReceiveBytes: Int64
    /* The scheduler this snapshot belongs to, kept so the post-drain queued-write
     * fence reads the same writer after `finish` has joined it. */
    private let writer: Http2WriteScheduler

    init(stream: Http2Stream) {
        writer = stream.writer
        maximumPendingWrites = stream.writer.maximumPendingWrites
        maximumPendingWriteBytes = stream.writer.maximumPendingBytes
        pendingFlowPermits = stream.flow.pendingPermitCount
        flowControlStalls = stream.flow.flowControlStalls
        activeStreams = stream.flow.activeStreamCount
        registryStreams = stream.streamRegistryCountForTest()
        bufferedReceiveBytes = stream.flow.bufferedReceiveBytes
    }

    /*
     * The graceful-outcome fence, called only after `finish()` joined the writer.
     *
     * `finish()` returns normally even when the scheduler ended in `Failed`: it
     * then aborts the transport and joins the writer, and that path clears
     * `queuedCount`. A queued-write count alone therefore cannot distinguish a
     * real drain from a faulted one - a fault writing the final WINDOW_UPDATE
     * after every response was consumed would still read zero.
     *
     * Two signals close that gap without any production change. First, this same
     * writer must have reached `Closed`; `Failed` is how a transport fault ends,
     * so a faulted writer is rejected here. Second, reaching this point means
     * `finish()` returned, and `finish` rethrows when the terminal's disposal is
     * unconfirmed, so a shutdown that did not actually retire the transport can
     * never get this far. Only then is the queued count a fact.
     */
    func drainedPendingWrites(): Int64 {
        match (writer.state) {
            case Http2WriteSchedulerState.Closed => writer.pendingWrites
            case other => throw IllegalStateException(
                "HTTP/2 writer did not close gracefully: ${schedulerStateName(other)}")
        }
    }
}

@When[test]
private func schedulerStateName(value: Http2WriteSchedulerState): String {
    match (value) {
        case Http2WriteSchedulerState.Open => "open"
        case Http2WriteSchedulerState.Closing => "closing"
        case Http2WriteSchedulerState.Closed => "closed"
        case Http2WriteSchedulerState.Failed => "failed"
    }
}

/* Queued writes observed after `finish` returned, i.e. after the scheduler's
 * graceful drain joined the writer task. */
/* One pass over one connection: identifier, measured group, the connection's
 * own occupancy snapshot, and the observed request counts. */
/* One pass: what was measured, the work-end occupancy, the post-drain write
 * count, and the request counts the batch protocol actually observed. */
@When[test]
private class MultiplexPass {
    let concurrency: Int64
    let measured: MultiplexMeasured
    let workEnd: Http2WorkEnd
    let drainedWrites: Int64
    let requested: Int64
    let served: Int64

    init(concurrency: Int64, measured: MultiplexMeasured, workEnd: Http2WorkEnd, drainedWrites: Int64,
        requested: Int64, served: Int64) {
        this.concurrency = concurrency
        this.measured = measured
        this.workEnd = workEnd
        this.drainedWrites = drainedWrites
        this.requested = requested
        this.served = served
    }
}

@When[test]
@Test
class Http2MultiplexBenchmarkTest {
    @TestCase
    func oneStreamBatch(): Unit { multiplexCase(1) }

    @TestCase
    func tenStreamBatch(): Unit { multiplexCase(10) }

    @TestCase
    func hundredStreamBatch(): Unit { multiplexCase(100) }

    @TestCase
    func hundredHttp1OwnerControl(): Unit {
        if (!multiplexEnabled()) { return }
        let control = runHttp1OwnerControl()
        if (control.connections != MultiplexControlConnections) {
            throw IllegalStateException("control used ${control.connections} HTTP/1 owners")
        }
        if (control.requests != MultiplexControlConnections) {
            throw IllegalStateException("control served ${control.requests} requests for 100 owners")
        }
        if (control.checksum != MultiplexControlConnections * 200) {
            throw IllegalStateException("control checksum ${control.checksum} is not 100 empty 200 responses")
        }
        /* One HTTP/2 connection per 100 H1 owners is 0.01 against the required
         * maximum 0.25; in integers, 1 * 4 <= 100. */
        if (MultiplexH2Connections * MultiplexRatioDenominator > control.connections) {
            throw IllegalStateException("control owner count does not prove the connection ratio")
        }
        println("HTTP2_BASELINE protocol=http1 concurrency=${MultiplexControlConnections} " +
            "requests=${control.requests} durationNs=${control.durationNs} " +
            "connections=${control.connections} checksum=${control.checksum} " +
            "h2Connections=${MultiplexH2Connections} " +
            "ratioNumerator=${MultiplexH2Connections} ratioDenominator=${control.connections}")
    }
}

@When[test]
private func multiplexEnabled(): Bool {
    match (getVariable("OROS_HTTP_BENCH")) {
        case Some(value) => value == "1"
        case None => false
    }
}

/* The default is the comparable shape. A smaller count exists only for a
 * functional smoke run; expected totals are computed from the actual count so
 * the assertions stay exact instead of being relaxed. */
@When[test]
private func multiplexMeasuredRounds(): Int64 {
    let text = match (getVariable("OROS_HTTP_BENCH_ROUNDS")) {
        case Some(value) => value
        case None => return MultiplexDefaultMeasuredRounds
    }
    let count = try { Int64.parse(text) } catch (_: Exception) {
        throw IllegalArgumentException("OROS_HTTP_BENCH_ROUNDS must be an integer")
    }
    if (count < 1 || count > MultiplexDefaultMeasuredRounds) {
        throw IllegalArgumentException("OROS_HTTP_BENCH_ROUNDS must be in 1..${MultiplexDefaultMeasuredRounds}")
    }
    count
}

@When[test]
private func multiplexCase(concurrency: Int64): Unit {
    if (!multiplexEnabled()) { return }
    let rounds = multiplexMeasuredRounds()
    let pass = runMultiplexPass(concurrency, rounds)
    requireMultiplexPass(pass, rounds)
    let end = pass.workEnd
    println("HTTP2_BENCH scenario=streams_${concurrency} concurrency=${pass.concurrency} " +
        "measuredRequests=${pass.measured.samples.size} durationNs=${pass.measured.durationNs} connections=1 " +
        "maxPendingWrites=${end.maximumPendingWrites} " +
        "maxPendingWriteBytes=${end.maximumPendingWriteBytes} " +
        "pendingWrites=${pass.drainedWrites} pendingFlowPermits=${end.pendingFlowPermits} " +
        "flowControlStalls=${end.flowControlStalls} activeStreams=${end.activeStreams} " +
        "checksum=${multiplexByteTotal(pass)} served=${pass.served} " +
        "batchDurationsNs=${joinValues(pass.measured.batchDurations)} " +
        "latenciesNs=${joinValues(pass.measured.latencies())}")
}

/* Expected path bytes for the measured rounds only: round numbers start after
 * the warm-up count and indices are 0-based, matching upstream. */
@When[test]
private func expectedMultiplexPathBytes(concurrency: Int64, rounds: Int64): Int64 {
    var total: Int64 = 0
    for (round in 0..rounds) {
        let label = round + MultiplexWarmupRounds
        for (index in 0..concurrency) {
            total += Int64("/${label}/${index}".size)
        }
    }
    total
}

@When[test]
private func multiplexByteTotal(pass: MultiplexPass): Int64 {
    var total: Int64 = 0
    for (sample in pass.measured.samples) { total += sample.pathBytes }
    total
}

@When[test]
private func requireMultiplexPass(pass: MultiplexPass, rounds: Int64): Unit {
    let label = "streams_${pass.concurrency}"
    let measured = pass.measured
    let expectedRequests = pass.concurrency * rounds
    if (measured.samples.size != expectedRequests) {
        throw IllegalStateException(
            "${label} produced ${measured.samples.size} samples, expected ${expectedRequests}")
    }
    if (pass.requested != expectedRequests ||
        pass.served != pass.concurrency * (rounds + MultiplexWarmupRounds)) {
        throw IllegalStateException("${label} request/peer counts disagree: " +
            "requested=${pass.requested} served=${pass.served}")
    }
    let expectedBytes = expectedMultiplexPathBytes(pass.concurrency, rounds)
    let actualBytes = multiplexByteTotal(pass)
    if (actualBytes != expectedBytes) {
        throw IllegalStateException("${label} body bytes ${actualBytes}, expected ${expectedBytes}")
    }
    for (sample in measured.samples) {
        if (sample.pathBytes <= 0) {
            throw IllegalStateException("${label} saw an empty path echo")
        }
        if (sample.latencyNs <= 0) {
            throw IllegalStateException("${label} saw a non-positive latency sample")
        }
    }
    if (measured.durationNs <= 0) {
        throw IllegalStateException("${label} measured no batch duration")
    }
    if (measured.batchDurations.size != rounds) {
        throw IllegalStateException("${label} retained ${measured.batchDurations.size} batch durations")
    }
    requireMultiplexOccupancy(pass, label)
}

/*
 * Bounds are judged at work end, retirement after the drain. The queued-write
 * count is only asserted once `finish` has joined the writer, because a body
 * that was fully drained may still leave one connection WINDOW_UPDATE queued.
 */
@When[test]
private func requireMultiplexOccupancy(pass: MultiplexPass, label: String): Unit {
    let end = pass.workEnd
    if (end.maximumPendingWrites > MultiplexMaximumPendingWrites) {
        throw IllegalStateException("${label} exceeded the write-count bound")
    }
    if (end.maximumPendingWriteBytes > MultiplexMaximumPendingWriteBytes) {
        throw IllegalStateException("${label} exceeded the write-byte bound")
    }
    if (pass.drainedWrites != 0) {
        throw IllegalStateException("${label} retained ${pass.drainedWrites} pending writes after the drain")
    }
    if (end.pendingFlowPermits != 0) {
        throw IllegalStateException("${label} retained ${end.pendingFlowPermits} flow permits")
    }
    if (end.activeStreams != 0) {
        throw IllegalStateException("${label} retained ${end.activeStreams} flow entries")
    }
    if (end.registryStreams != 0) {
        throw IllegalStateException("${label} retained ${end.registryStreams} registered streams")
    }
    if (end.bufferedReceiveBytes != 0) {
        throw IllegalStateException("${label} retained ${end.bufferedReceiveBytes} receive bytes")
    }
}

/*
 * One bounded connection and one peer: warm-up batches, then measured batches.
 * Setup, both protocol tasks and the final finish are outside every measured
 * span. The peer owns its own state machine and HPACK direction; the client is
 * the real `Http2Connection`.
 */
@When[test]
private func runMultiplexPass(concurrency: Int64, rounds: Int64): MultiplexPass {
    spawnScoped({ => multiplexSession(concurrency, rounds) }).await()
}

/*
 * Warm-up batches, the measured batches and the work-end snapshot. The last
 * measured stream still names the connection's scheduler, flow and registry
 * owners, and the connection is still open here, so the snapshot is real state
 * rather than a post-retirement zero.
 */
@When[test]
private func measureMultiplex(connection: Http2Connection, concurrency: Int64, rounds: Int64):
    MultiplexPass {
    for (round in 0..MultiplexWarmupRounds) {
        let _ = runMultiplexBatch(connection, concurrency, round, None<ArrayList<MultiplexSample>>)
    }
    let samples = ArrayList<MultiplexSample>()
    let durations = ArrayList<Int64>()
    var last: ?Http2Stream = None<Http2Stream>
    let started = MonoTime.now()
    for (round in 0..rounds) {
        let batch = runMultiplexBatch(connection, concurrency, round + MultiplexWarmupRounds, Some(samples))
        durations.add(batch.durationNs)
        last = Some(batch.lastStream())
    }
    let elapsed = (MonoTime.now() - started).toNanoseconds()
    let workEnd = Http2WorkEnd(last.getOrThrow())
    /* The drained count and observed served total are filled by the session,
     * which alone can retire the writer and join the peer. */
    MultiplexPass(concurrency, MultiplexMeasured(samples.toArray(), durations.toArray(), elapsed), workEnd,
        0, concurrency * rounds, 0)
}

/*
 * The initiating failure. A client fault is normally primary, but when the peer
 * has already completed with its own failure that peer fault caused this one
 * (a closed transport, a truncated reply), so the peer's exception is reported
 * instead. `tryAwait` never blocks and never joins.
 */
@When[test]
private func initiatingFault(peer: ScopeTask<Int64>, client: Exception): Exception {
    match (peerFailure(peer)) {
        case Some(caught) => caught
        case None => client
    }
}

/* The peer's own exception if it already completed with one; never blocks. */
@When[test]
private func peerFailure(peer: ScopeTask<Int64>): ?Exception {
    try {
        let _ = peer.tryAwait()
        None<Exception>
    } catch (caught: Exception) {
        Some(caught)
    }
}

/* Both sides must stop before either join: a failed request can leave the peer
 * waiting for a batch that will never arrive, and a failed peer can leave the
 * client blocked on a body read. Abort covers an already-terminal side too. */
@When[test]
private func unblockMultiplexBoth(connection: Http2Connection, serverTerminal: HttpMemoryDuplexTerminal): Unit {
    try { connection.abort() } catch (_: Exception) {} catch (_: Error) {}
    try { serverTerminal.abort() } catch (_: Exception) {} catch (_: Error) {}
}

@When[test]
private func multiplexSession(concurrency: Int64, rounds: Int64): MultiplexPass {
    let (clientDuplex, serverDuplex) = benchmarkMemoryDuplex(MultiplexDuplexCapacity, MultiplexMaximumWrite)
    let batches = rounds + MultiplexWarmupRounds
    let clientTerminal = memoryTerminalOf(clientDuplex)
    let serverTerminal = memoryTerminalOf(serverDuplex)
    /* A peer that throws retires its own endpoint before it exits, so a client
     * blocked on a batch that will never arrive observes EOF instead of waiting
     * for a join that cannot complete. */
    let peer = spawnScoped {
        try {
            MultiplexPeer(serverDuplex).serveBatches(concurrency, batches)
        } catch (caught: Exception) {
            try { serverTerminal.abort() } catch (_: Exception) {} catch (_: Error) {}
            throw caught
        }
    }
    let connection = Http2Connection.client(clientDuplex,
        limits: Http2Limits(maxConcurrentStreams: MultiplexLocalStreamCap),
        connectionLimits: Http2ConnectionLimits(maxPendingWrites: UInt32(MultiplexMaximumPendingWrites),
            maxPendingWriteBytes: MultiplexMaximumPendingWriteBytes, maxConcurrentStreams: MultiplexLocalStreamCap))
    var measurement: ?MultiplexPass = None<MultiplexPass>
    var failure: ?Exception = None<Exception>
    try {
        connection.start()
        connection.awaitReady()
        measurement = Some(measureMultiplex(connection, concurrency, rounds))
    } catch (caught: Exception) {
        failure = Some(initiatingFault(peer, caught))
        unblockMultiplexBoth(connection, serverTerminal)
    }
    /* A peer that already failed must not leave the client waiting on a batch
     * it can no longer receive: even on a pass that looked healthy, abort the
     * client before joining, and keep the peer's fault as the first failure. */
    if (failure.isNone()) {
        if (let Some(peerFault) <- peerFailure(peer)) {
            failure = Some(peerFault)
            unblockMultiplexBoth(connection, serverTerminal)
        }
    }
    var served: Int64 = 0
    try { served = peer.await() } catch (caught: Exception) {
        if (failure.isNone()) { failure = Some(caught) }
    }
    var drainedWrites: Int64 = 0
    try {
        if (failure.isSome()) {
            connection.abort()
        } else {
            /* `finish` drains the writer and joins both protocol tasks; only
             * then is a zero queued-write count a real fence. */
            connection.finish()
            drainedWrites = measurement.getOrThrow().workEnd.drainedPendingWrites()
        }
    } catch (caught: Exception) {
        if (failure.isNone()) { failure = Some(caught) }
        unblockMultiplexBoth(connection, serverTerminal)
    }
    try {
        if (failure.isSome()) { serverTerminal.abort() } else { serverTerminal.close() }
    } catch (caught: Exception) {
        if (failure.isNone()) { failure = Some(caught) }
    }
    try { clientTerminal.close() } catch (caught: Exception) {
        if (failure.isNone()) { failure = Some(caught) }
    }
    if (let Some(caught) <- failure) { throw caught }
    let result = measurement.getOrThrow()
    MultiplexPass(concurrency, result.measured, result.workEnd, drainedWrites, result.requested, served)
}

/* One batch: spawn every request first, then join. The peer sees the whole
 * batch before any reply, so this is a coordinated reverse response, not a
 * preloaded one. */


/*
 * One batch's coordination: each child attributes its own failure, the first
 * arrival becomes the shared cause, and publishing it wakes every sibling and
 * stops new stream work. `awaiting` counts the children still inside their
 * request body, so the coordinator can tell "a sibling is about to wake" from
 * "no sibling will ever wake it".
 */
@When[test]
class MultiplexBatchCause {
    private let gate = Mutex()
    private var changed: Condition
    private let stop = CancellationSource()
    private var cause: ?Exception = None<Exception>
    private var awaiting: Int64 = 0
    private var outstanding: Int64 = 0
    private var latest: ?Http2Stream = None<Http2Stream>
    /* Filled by the coordinator once the batch settles. */
    var durationNs: Int64 = 0

    init(children: Int64) {
        changed = synchronized(gate) { gate.condition() }
        outstanding = children
    }

    prop token: CancellationToken { get() { stop.token } }

    /* From a child: the first failure wins and becomes the shared cause. */
    func publish(failure: Exception): Unit {
        synchronized(gate) {
            if (cause.isNone()) { cause = Some(failure) }
            changed.notifyAll()
        }
    }

    func enter(): Unit {
        synchronized(gate) {
            awaiting++
            changed.notifyAll()
        }
    }

    func leave(): Unit {
        synchronized(gate) {
            awaiting--
            changed.notifyAll()
        }
    }

    func complete(): Unit {
        synchronized(gate) {
            outstanding--
            changed.notifyAll()
        }
    }

    func observed(): ?Exception {
        synchronized(gate) { cause }
    }

    /* Decide before joining any child, including one that has not started. */
    func settle(budget: Duration, clock: Clock): Bool {
        let deadline = clock.now() + budget
        let (ready, stopBatch) = synchronized(gate) {
            /* Keep waiting until the batch is decided: a failure, or every child
             * finished. A child merely entering/leaving its request body is not
             * a decision. */
            while (cause.isNone() && outstanding > 0 && deadline - clock.now() > Duration.Zero) {
                changed.wait(timeout: deadline - clock.now())
            }
            (cause.isSome() || outstanding == 0, cause.isSome() || outstanding > 0)
        }
        if (stopBatch) { stop.cancel() }
        ready
    }

    /* Stored by a successful child for the work-end snapshot. */
    func record(stream: Http2Stream): Unit {
        synchronized(gate) {
            latest = Some(stream)
            changed.notifyAll()
        }
    }

    func lastStream(): Http2Stream {
        synchronized(gate) {
            match (latest) {
                case Some(stream) => stream
                case None => throw IllegalStateException("no HTTP/2 stream completed in the batch")
            }
        }
    }

    /* Test synchronization: count children that reached the response wait. */
    func awaitAwaiting(count: Int64, budget: Duration, clock: Clock): Bool {
        let deadline = clock.now() + budget
        synchronized(gate) {
            while (awaiting < count && outstanding > 0 && deadline - clock.now() > Duration.Zero) {
                changed.wait(timeout: deadline - clock.now())
            }
            awaiting >= count
        }
    }
}


/*
 * One batch: every request is spawned before any is joined. The peer sees the
 * whole batch before replying, so this is a coordinated reverse response, not a
 * preloaded one. Waiting happens in the coordinator, never inside an ordered
 * child join, so a later child's pre-HEADERS failure can wake an earlier child
 * that is already blocked on a response.
 */
@When[test]
func runMultiplexBatch(connection: Http2Connection, concurrency: Int64, round: Int64,
    latencies: ?ArrayList<MultiplexSample>): MultiplexBatchCause {
    let started = MonoTime.now()
    let cause = MultiplexBatchCause(concurrency)
    let requests = ArrayList<ScopeTask<?MultiplexSample>>()
    for (index in 0..concurrency) {
        let captured = index
        let path = "/${round}/${captured}"
        requests.add(spawnScoped { => multiplexChild(connection, path, cause) })
    }
    /* Never join before the batch settles: a blocked sibling must be woken by
     * the shared cause, not waited on in submission order. */
    let settled = cause.settle(MultiplexBatchSettleBudget, connection.clock)
    /* Samples are collected here, on one thread, in submission order: a shared
     * list mutated by 100 concurrent children would lose entries. */
    for (request in requests) {
        try {
            if (let Some(sample) <- request.await()) {
                if (let Some(output) <- latencies) { output.add(sample) }
            }
        } catch (_: Exception) {
            /* Already published by the child; the shared cause decides. */
        }
    }
    if (!settled) {
        throw IllegalStateException("batch ${round} did not settle within the liveness bound")
    }
    if (let Some(caught) <- cause.observed()) { throw caught }
    cause.durationNs = (MonoTime.now() - started).toNanoseconds()
    cause
}

/*
 * One child owns its own failure: it publishes the exception to the shared
 * cause and rethrows, so both the coordinator and its own join observe it.
 */
@When[test]
func multiplexChild(connection: Http2Connection, path: String, cause: MultiplexBatchCause):
    ?MultiplexSample {
    try {
        let exchange = multiplexRequest(connection, path, cause)
        cause.record(exchange.stream)
        exchange.sample
    } catch (caught: Exception) {
        cause.publish(caught)
        throw caught
    } finally {
        cause.complete()
    }
}

/* One finished exchange: its sample plus the stream whose connection-scoped
 * owners the final occupancy snapshot is read from. */
@When[test]
private class MultiplexExchange {
    let sample: MultiplexSample
    let stream: Http2Stream

    init(sample: MultiplexSample, stream: Http2Stream) {
        this.sample = sample
        this.stream = stream
    }
}

/* Latency ends after body drain and stream release, as upstream does. */
@When[test]
private func multiplexRequest(connection: Http2Connection, path: String, cause: MultiplexBatchCause):
    MultiplexExchange {
    let options = IOOptions(token: cause.token)
    let started = MonoTime.now()
    let stream = connection.openRequest("GET", "https", "benchmark.test", path, endStreamOnHeaders: true,
        options: options)
    cause.enter()
    let head = try { stream.awaitResponse(options: options) } finally { cause.leave() }
    let reader = stream.reader()
    let received = ArrayList<Byte>()
    let buffer = Array<Byte>(64, repeat: 0)
    while (true) {
        let count = reader.read(buffer, options: options)
        if (count == 0) { break }
        for (index in 0..count) { received.add(buffer[index]) }
    }
    let body = String.fromUtf8(received.toArray())
    stream.close()
    let latency = (MonoTime.now() - started).toNanoseconds()
    if (head.status != 200) {
        throw IllegalStateException("stream ${stream.id.value} returned status ${head.status}")
    }
    if (body != path) {
        throw IllegalStateException("stream ${stream.id.value} returned \"${body}\" for \"${path}\"")
    }
    MultiplexExchange(MultiplexSample(latency, Int64(body.size)), stream)
}

/* One request as the peer saw it, in arrival order. */
@When[test]
private class MultiplexPeerRequest {
    let streamId: Http2StreamId
    let path: String

    init(streamId: Http2StreamId, path: String) {
        this.streamId = streamId
        this.path = path
    }
}

/*
 * Starts the scripted peer for one bounded pass. The peer class stays private to
 * this file; the controls need only "serve this many full batches", which is
 * exactly what the measured workload asks of it.
 */
@When[test]
func spawnMultiplexPeer(duplex: HttpDuplex, concurrency: Int64, batches: Int64): ScopeTask<Int64> {
    spawnScoped { => MultiplexPeer(duplex).serveBatches(concurrency, batches) }
}

/*
 * Wire primitives over one side of the fixture. The fixture's bounded writer
 * caps one call, so the write loop only tolerates short progress; both
 * directions are driven by the single peer task, so no lock is needed.
 */
@When[test]
private class MultiplexPeerTransport {
    private let duplex: HttpDuplex

    init(duplex: HttpDuplex) { this.duplex = duplex }

    func writeAll(bytes: Array<Byte>): Unit {
        var offset: Int64 = 0
        let view = ByteView(bytes)
        while (offset < bytes.size) {
            let count = duplex.writer.write(view.slice(offset, bytes.size - offset), options: IOOptions())
            if (count <= 0 || count > bytes.size - offset) {
                throw IOException(IOErrorKind.Faulted, "HTTP/2 benchmark peer write made no progress")
            }
            offset += count
        }
    }

    func readExact(count: Int64): Array<Byte> {
        let output = ArrayList<Byte>()
        while (output.size < count) {
            let chunk = Array<Byte>(count - output.size, repeat: 0)
            let read = duplex.reader.read(chunk, options: IOOptions())
            if (read <= 0) { break }
            for (index in 0..read) { output.add(chunk[index]) }
        }
        output.toArray()
    }
}

/*
 * A minimal but real HTTP/2 server peer: it accepts the client preface, sends
 * its own SETTINGS with the peer stream cap, drives the actual protocol state
 * machine and its own HPACK decoder/encoder, and answers only after a full
 * batch has arrived. No response is preloaded.
 */
@When[test]
private class MultiplexPeer {
    private let wire: MultiplexPeerTransport
    private let reader: DirectReader
    private let machine = Http2ConnectionStateMachine(Http2ConnectionRole.Server)
    private let parser = Http2FrameParser()
    private let decoder = HpackDecoder()
    private let encoder = HpackEncoder()
    private let readBuffer = Array<Byte>(MultiplexPeerReadBuffer, repeat: 0)

    init(duplex: HttpDuplex) {
        wire = MultiplexPeerTransport(duplex)
        reader = duplex.reader
    }

    func serveBatches(concurrency: Int64, batches: Int64): Int64 {
        let preface = http2ClientPreface()
        let magic = wire.readExact(preface.size)
        if (magic.size != preface.size) { throw IllegalStateException("peer missed the client preface") }
        let _ = machine.acceptClientPreface(magic)
        /* The server start already emits the serialized SETTINGS frame. */
        wire.writeAll(machine.start(settings: [
            Http2Setting(Http2SettingId.MaxConcurrentStreams, UInt32(concurrency))
        ]))
        var served: Int64 = 0
        for (_ in 0..batches) {
            let pending = receiveBatch(concurrency)
            var index = pending.size - 1
            while (index >= 0) {
                sendReply(pending[index])
                served += 1
                index--
            }
        }
        served
    }

    private func receiveBatch(expected: Int64): Array<MultiplexPeerRequest> {
        let pending = ArrayList<MultiplexPeerRequest>()
        while (pending.size < expected) {
            let count = reader.read(readBuffer, options: IOOptions())
            if (count <= 0) {
                throw IOException(IOErrorKind.UnexpectedEof, "HTTP/2 benchmark peer ended mid-batch")
            }
            for (frame in parser.feed(readBuffer[0..count])) {
                let result: Http2ConnectionReceiveResult = machine.receive(frame)
                for (outbound in result.outbound) {
                    wire.writeAll(serializeHttp2Frame(outbound))
                }
                if (let Some(block) <- result.headerBlock) {
                    pending.add(MultiplexPeerRequest(block.streamId, decodePath(block)))
                }
            }
        }
        pending.toArray()
    }

    private func decodePath(block: Http2HeaderBlock): String {
        for (field in decoder.decode(block.bytes)) {
            if (field.name == ":path") { return field.value }
        }
        throw IllegalStateException("benchmark request had no :path")
    }

    private func sendReply(request: MultiplexPeerRequest): Unit {
        let body = request.path.toArray()
        let block = encoder.encode([
            HpackFieldEncoding(HpackHeaderField(":status", "200")),
            HpackFieldEncoding(HpackHeaderField("content-length", "${body.size}"))
        ])
        wire.writeAll(serializeHttp2Frame(Http2Frame(
            Http2FrameHeader(UInt32(block.size), Http2FrameType.Headers, Http2Flags(raw: 0x04u8), request.streamId),
            block
        )))
        wire.writeAll(serializeHttp2Frame(Http2Frame(
            Http2FrameHeader(UInt32(body.size), Http2FrameType.Data, Http2Flags(raw: 0x01u8), request.streamId),
            body
        )))
    }
}

/* ---- HTTP/1 ownership control ---- */

@When[test]
private class Http1ControlResult {
    let connections: Int64
    let requests: Int64
    let checksum: Int64
    let durationNs: Int64

    init(connections: Int64, requests: Int64, checksum: Int64, durationNs: Int64) {
        this.connections = connections
        this.requests = requests
        this.checksum = checksum
        this.durationNs = durationNs
    }
}

/* 100 simultaneous GETs, each on its own 64 KiB duplex, one empty 200 per
 * owner. The duration is the join of every owner, not a throughput claim. */
@When[test]
private func runHttp1OwnerControl(): Http1ControlResult {
    spawnScoped {
        let started = MonoTime.now()
        let owners = ArrayList<ScopeTask<(Int64, Int64)>>()
        for (index in 0..MultiplexControlConnections) {
            owners.add(spawnScoped { => http1Owner(index) })
        }
        var checksum: Int64 = 0
        var requests: Int64 = 0
        for (owner in owners) {
            let (status, served) = owner.await()
            checksum += status
            requests += served
        }
        let elapsed = (MonoTime.now() - started).toNanoseconds()
        Http1ControlResult(MultiplexControlConnections, requests, checksum, elapsed)
    }.await()
}

@When[test]
private func http1Owner(index: Int64): (Int64, Int64) {
    let (clientDuplex, serverDuplex) = benchmarkMemoryDuplex(MultiplexControlCapacity, MultiplexControlMaximumWrite)
    let target = "/${index}"
    let clientTerminal = memoryTerminalOf(clientDuplex)
    let serverTerminal = memoryTerminalOf(serverDuplex)
    let serving = spawnScoped { => serveHttp1Once(serverDuplex, target) }
    /* The fixture owns both terminals; HTTP only borrows the duplex. */
    let connection = HttpClientConnection(HttpOrigin.parse("http://benchmark.test${target}"), clientDuplex,
        ownership: Http1ConnectionOwnership.Borrowed, readSize: 4096)
    var status: Int64 = 0
    var failure: ?Exception = None
    try {
        let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")))
        if (response.head.status != 200) {
            throw IllegalStateException("control response status ${response.head.status}")
        }
        match (response.head.framing) {
            case Http1BodyFraming.Empty => ()
            case _ => throw IllegalStateException("control response was not framed empty")
        }
        if (response.body.read(Array<Byte>(1, repeat: 0), options: IOOptions()) != 0) {
            throw IllegalStateException("control response carried a body")
        }
        if (!response.body.isComplete) {
            throw IllegalStateException("control response body was not complete")
        }
        match (response.release()) {
            case Http1Release.Reusable => ()
            case Http1Release.Discarded => throw IllegalStateException("control response lost its own connection")
        }
        status = Int64(response.head.status)
    } catch (caught: Exception) {
        failure = Some(caught)
    }
    try { connection.close() } catch (caught: Exception) {
        if (failure.isNone()) { failure = Some(caught) }
    }
    let served = try { serving.await() } catch (caught: Exception) {
        if (failure.isNone()) { failure = Some(caught) }
        0
    }
    try { clientTerminal.close() } catch (caught: Exception) {
        if (failure.isNone()) { failure = Some(caught) }
    }
    try { serverTerminal.close() } catch (caught: Exception) {
        if (failure.isNone()) { failure = Some(caught) }
    }
    if (let Some(caught) <- failure) { throw caught }
    (status, served)
}

@When[test]
private func serveHttp1Once(duplex: HttpDuplex, expected: String): Int64 {
    let server = Http1ServerConnection(duplex, ownership: Http1ConnectionOwnership.Borrowed, readSize: 4096)
    try {
        match (server.nextRequest()) {
            case Some(request) =>
                if (request.head.method.value != "GET") {
                    throw IllegalStateException("control server received ${request.head.method.value}")
                }
                if (request.head.target != expected) {
                    throw IllegalStateException("control server received ${request.head.target}")
                }
                if (request.body.read(Array<Byte>(1, repeat: 0), options: IOOptions()) != 0) {
                    throw IllegalStateException("control request carried a body")
                }
                let _ = server.sendResponse(Http1ServerResponse(200, reason: "OK"))
                1
            case None => 0
        }
    } finally {
        server.close()
    }
}

/* ---- shared formatting ---- */

/* One comma-joined sample list, so both record fields share one formatter. */
@When[test]
private func joinValues(values: Array<Int64>): String {
    let output = StringBuilder()
    for (index in 0..values.size) {
        if (index > 0) { output.append(",") }
        output.append("${values[index]}")
    }
    output.toString()
}
