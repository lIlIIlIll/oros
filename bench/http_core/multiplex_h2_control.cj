/*
 * Red controls for the M6-020 multiplex workload in `multiplex_h2.cj`.
 *
 * These two cases prove properties the measured workload cannot show by
 * passing: that a later request failing before HEADERS wakes an earlier sibling
 * already blocked on its response, and that a transport fault on the final
 * post-response write is rejected by the drain fence. They inject failures on
 * purpose, so they are kept out of the workload file and out of the measured
 * aggregate; the runner selects each one in its own fresh process.
 *
 * Staging: `bench/http_core/run.py` copies this source into a frozen tree as
 * `core/src/http/multiplex_h2_control_test.cj`, next to
 * `multiplex_h2_test.cj`. Both declare `package oros.http`, so the controls
 * reuse the workload's real session seam - `MultiplexBatchCause`,
 * `multiplexChild`, `runMultiplexBatch`, `Http2WorkEnd`, `spawnMultiplexPeer`
 * and the fixture - and add only their own injected-write machinery.
 */

package oros.http

@When[test]
import std.collection.ArrayList
@When[test]
import std.core.Duration
@When[test]
import std.sync.AtomicBool
@When[test]
import std.time.MonoTime
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*
@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.io.{DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}

/*
 * One-shot latch the injected writer reads on every write. The case raises it
 * on its own thread and the connection's writer task reads it; the atomic
 * store/load publishes the flip without a lock.
 */
@When[test]
private class MultiplexArm {
    private let armed = AtomicBool(false)

    func raise(): Unit { armed.store(true) }
    func isArmed(): Bool { armed.load() }
}

/*
 * Refuses every transport write while armed, so a real scheduler failure - not
 * a synthetic counter - decides whether the drain fence is honest.
 */
@When[test]
private class MultiplexFaultingWriter <: DirectWriter {
    private let inner: DirectWriter
    private let arm: MultiplexArm

    init(inner: DirectWriter, arm: MultiplexArm) {
        this.inner = inner
        this.arm = arm
    }

    public prop clock: Clock { get() { inner.clock } }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        if (arm.isArmed()) { throw IOException(IOErrorKind.Faulted, "benchmark final write refused") }
        inner.write(source, options: options)
    }
}

@When[test]
@Test
class Http2MultiplexOrderingControlTest {
    /*
     * The ordering case: the earlier child is provably inside `awaitResponse`
     * (the peer holds a two-request batch for the second one), then the later
     * child fails before HEADERS. The shared cause must be the later child's own
     * exception, the earlier child must be woken by it rather than waited on, and
     * the batch must settle inside the liveness bound.
     */
    @TestCase
    func laterPreHeadersFailureWakesEarlierAwaitingChild(): Unit {
        spawnScoped({ =>
            let (clientDuplex, serverDuplex) = benchmarkMemoryDuplex(MultiplexControlCapacity,
                MultiplexControlMaximumWrite)
            let serverTerminal = memoryTerminalOf(serverDuplex)
            /* The peer wants both requests before it answers, so the earlier one
             * is never answered on its own. */
            let peer = spawnMultiplexPeer(serverDuplex, 2, 1)
            let connection = Http2Connection.client(clientDuplex)
            let cause = MultiplexBatchCause(2)
            var awaiting = false
            var surfaced = ""
            let started = MonoTime.now()
            try {
                connection.start()
                connection.awaitReady()
                let earlier = spawnScoped { => multiplexChild(connection, "/control/0", cause) }
                awaiting = cause.awaitAwaiting(1, MultiplexBatchSettleBudget, connection.clock)
                /* Refused locally, before any HEADERS reaches the wire. */
                let later = spawnScoped { => multiplexChild(connection, "not-an-origin-path", cause) }
                let settled = cause.settle(MultiplexBatchSettleBudget, connection.clock)
                if (!settled) { throw IllegalStateException("control batch did not settle") }
                for (task in [earlier, later]) {
                    try { let _ = task.await() } catch (_: Exception) {}
                }
                surfaced = cause.observed().getOrThrow().message
            } finally {
                try { connection.abort() } catch (_: Exception) {}
                try { let _ = peer.await() } catch (_: Exception) {}
                serverTerminal.abort()
            }
            let elapsed = (MonoTime.now() - started).toNanoseconds()
            if (!awaiting) {
                throw IllegalStateException("the earlier child never reached its response wait")
            }
            if (surfaced != "HTTP/2 :path must be an origin-form target") {
                throw IllegalStateException("the shared cause was not the later child's failure: ${surfaced}")
            }
            println("HTTP2_CONTROL scenario=later_pre_headers_failure earlierAwaiting=${awaiting} " +
                "surfaced=\"${surfaced}\" elapsedNs=${elapsed} preservedOriginal=true")
        }).await()
    }

    @TestCase
    func undecidedChildrenInheritStopBeforeEnteringARequest(): Unit {
        let clock = SystemClock()
        let failed = MultiplexBatchCause(2)
        let initiating = IllegalArgumentException("request refused before HEADERS")
        failed.publish(initiating)
        failed.complete()
        @Expect(failed.settle(Duration.Zero, clock))
        @Expect(refEq(failed.observed().getOrThrow(), initiating))
        requireMultiplexStop(failed, clock)

        let expired = MultiplexBatchCause(2)
        @Expect(!expired.settle(Duration.Zero, clock))
        requireMultiplexStop(expired, clock)
    }
}

@When[test]
private func requireMultiplexStop(cause: MultiplexBatchCause, clock: Clock): Unit {
    let error = @AssertThrows[IOException](IOOptions(token: cause.token).checkActive(clock))
    @Expect(error.kind == IOErrorKind.Cancelled && error.transferred == 0)
}

@When[test]
@Test
class Http2MultiplexFenceControlTest {
    /*
     * A fault on the very last write after every response was consumed: the
     * scheduler ends `Failed`, its queued count is cleared, and only the
     * graceful-outcome fence can reject the pass.
     */
    @TestCase
    func finalWindowUpdateWriteFaultRejectsTheDrainFence(): Unit {
        spawnScoped({ =>
            let (plainDuplex, serverDuplex) = benchmarkMemoryDuplex(MultiplexControlCapacity,
                MultiplexControlMaximumWrite)
            let serverTerminal = memoryTerminalOf(serverDuplex)
            let arm = MultiplexArm()
            let poisoned = HttpDuplex(plainDuplex.reader,
                MultiplexFaultingWriter(plainDuplex.writer, arm), plainDuplex.resource)
            let peer = spawnMultiplexPeer(serverDuplex, 1, 3)
            let connection = Http2Connection.client(poisoned)
            var finishFailed = false
            var fenceRejected = false
            var fence = "none"
            try {
                connection.start()
                connection.awaitReady()
                let warm = runMultiplexBatch(connection, 1, 0, None<ArrayList<MultiplexSample>>)
                let measured = runMultiplexBatch(connection, 1, 2, None<ArrayList<MultiplexSample>>)
                /* Responses are fully consumed; connection-level credit is still
                 * owed, and a graceful shutdown queues a GOAWAY. Both are real
                 * post-response writes on this writer. */
                arm.raise()
                try { connection.shutdown() } catch (_: Exception) {}
                try {
                    connection.finish()
                } catch (_: Exception) {
                    finishFailed = true
                }
                let _ = warm.durationNs
                let workEnd = Http2WorkEnd(measured.lastStream())
                try {
                    let _ = workEnd.drainedPendingWrites()
                } catch (caught: Exception) {
                    fenceRejected = true
                    fence = caught.message
                }
            } finally {
                try { connection.abort() } catch (_: Exception) {}
                try { let _ = peer.await() } catch (_: Exception) {}
                serverTerminal.abort()
            }
            if (!fenceRejected) {
                throw IllegalStateException("the drain fence accepted a failed writer")
            }
            println("HTTP2_CONTROL scenario=final_write_fault finishFailed=${finishFailed} " +
                "fence=\"${fence}\" fenceRejected=${fenceRejected}")
        }).await()
    }
}
