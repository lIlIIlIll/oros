/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/http/websocket_lifecycle_test.cj, src/internal/http2/observability_test.cj,
 * and src/internal/http_resource_observation_test.cj.
 * Exercises W6 WebSocket frame/session deadlines, HTTP/2 active body wait timeout/cancel
 * reclamation, and operational refusal vs diagnostic snapshot counting. */
package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{DirectResource, IOErrorKind, IOException, IOOptions, pipeDirectOnClock}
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
private class W6PipeDuplex <: DirectResource {
    private let c: Clock
    private let onClose: () -> Unit
    private var closedFlag = false

    init(clock: Clock, onClose: () -> Unit) {
        this.c = clock
        this.onClose = onClose
    }

    public prop clock: Clock { get() { c } }
    public func close(options!: IOOptions = IOOptions()): Unit {
        if (!closedFlag) { closedFlag = true; onClose() }
    }
    public func abort(): Unit { close() }
    public func isClosed(): Bool { closedFlag }
}

@When[test]
@Test
func websocketSessionSeparatesHandshakeAndFrameDeadlinesAndStopsQueuedReaders(): Unit {
    // Part 1: A completed handshake deadline does not become the session lifetime;
    // subsequent frame reads succeed with their own IOOptions on a ManualClock.
    let clock = ManualClock()
    let (s2cR, s2cW) = pipeDirectOnClock(4096, clock)
    let (c2sR, c2sW) = pipeDirectOnClock(4096, clock)
    let term = W6PipeDuplex(clock, { => s2cR.close(); s2cW.close(); c2sR.close(); c2sW.close() })
    let session = WebSocketSession(HttpDuplex(s2cR, c2sW, term), WebSocketRole.Client, None)
    try {
        // Advance clock past what would have been a 10ms handshake deadline, then feed a valid server binary frame.
        clock.advance(50 * Duration.millisecond)
        // Unmasked server binary frame: FIN=1, opcode=2, len=2, payload=[4, 5]
        let frameBytes: Array<Byte> = [0x82u8, 0x02u8, 0x04u8, 0x05u8]
        spawnScoped {
            let _ = s2cW.write(ByteView(frameBytes), options: IOOptions())
        }.await()
        let msg = spawnScoped {
            session.receive(options: IOOptions(deadline: Some(clock.now() + Duration.second)))
        }.await()
        @Expect(msg.payload, [4u8, 5u8])

        // Part 2: Tighter frame deadline expires deterministically without waiting for a longer session budget.
        let frameDeadline = clock.now() + 20 * Duration.millisecond
        let timed = spawnScoped {
            try {
                let _ = session.receive(options: IOOptions(deadline: Some(frameDeadline)))
                false
            } catch (_: WebSocketException) { true }
              catch (e: IOException) { e.kind == IOErrorKind.TimedOut }
        }
        clock.advance(25 * Duration.millisecond)
        @Expect(timed.await())
    } finally {
        spawnScoped { session.abort(); term.close() }.await()
    }

    // Part 3: Shared cancellation token stops an active WebSocket reader and closes the session cleanly.
    let clock2 = ManualClock()
    let (r2, w2) = pipeDirectOnClock(4096, clock2)
    let (r3, w3) = pipeDirectOnClock(4096, clock2)
    let term2 = W6PipeDuplex(clock2, { => r2.close(); w2.close(); r3.close(); w3.close() })
    let session2 = WebSocketSession(HttpDuplex(r2, w3, term2), WebSocketRole.Client, None)
    let cancel = CancellationSource()
    try {
        let active = spawnScoped {
            try {
                let _ = session2.receive(options: IOOptions(token: cancel.token))
                false
            } catch (_: WebSocketException) { true }
              catch (e: IOException) { e.kind == IOErrorKind.Cancelled }
        }
        let _ = cancel.cancel()
        @Expect(active.await())
    } finally {
        spawnScoped { session2.abort(); term2.close() }.await()
    }
}

@When[test]
@Test
func http2ActiveBodyWaitReportsTimeoutAndCancellationAndReclaimsStream(): Unit {
    for (useCancel in [false, true]) {
        let clock = ManualClock()
        let f = ConnectionFixture(true, clock: clock)
        try {
            f.start(); f.handshake()
            let stream = f.inScope({ =>
                f.connection.openRequest("GET", "https", "example.test", "/wait", endStreamOnHeaders: true)
            })
            let _ = f.inScope({ => f.transport.nextFrame() })
            // Send 200 HEADERS without END_STREAM and without DATA so body read blocks.
            f.respondScoped(stream.id, 200, [], endStream: false)
            @Expect(f.inScope({ => stream.awaitResponse().status }), 200)

            let cancel = CancellationSource()
            let opts = if (useCancel) {
                IOOptions(token: cancel.token)
            } else {
                IOOptions(deadline: Some(clock.now() + 20 * Duration.millisecond))
            }
            let reading = spawnScoped {
                try {
                    let _ = stream.reader().read(Array<Byte>(16, repeat: 0u8), options: opts)
                    IOErrorKind.Other
                } catch (e: IOException) { e.kind }
            }
            if (useCancel) {
                let _ = cancel.cancel()
                @Expect(reading.await(), IOErrorKind.Cancelled)
            } else {
                clock.advance(25 * Duration.millisecond)
                @Expect(reading.await(), IOErrorKind.TimedOut)
            }
            f.inScope({ => stream.close() })
            @Expect(f.connection.streamRegistryCountForTest(), 0)
        } finally { f.close() }
    }
}

@When[test]
@Test
func resourceQuotaCountsOperationalRefusalsWithoutCountingDiagnosticSnapshots(): Unit {
    let origin = HttpOrigin.parse("http://quota.example.test:80")
    let policy = HttpRequestPolicy(
        maximumRequests: 1,
        maximumRequestsPerOrigin: 1,
        maximumOwners: 1,
        maximumWaiters: 0
    )
    let ledger = HttpRequestLedger(policy, Monitor(), SystemClock())
    spawnScoped {
        let first = ledger.begin(origin, IOOptions())
        try {
            // Diagnostic snapshots never increment refusal counts.
            let s0 = ledger.snapshot()
            let s1 = ledger.snapshot()
            @Expect(s0.activeRequests == 1 && s0.rejectedRequests == 0)
            @Expect(s1.activeRequests == 1 && s1.rejectedRequests == 0)

            // Two explicit operational refusals from independent tasks increment rejectedRequests exactly twice.
            for (_ in 0..2) {
                let kind = spawnScoped {
                    try {
                        let extra = ledger.begin(origin, IOOptions())
                        extra.fail()
                        IOErrorKind.Other
                    } catch (e: IOException) { e.kind }
                }.await()
                @Expect(kind, IOErrorKind.Busy)
            }
            let s2 = ledger.snapshot()
            @Expect(s2.rejectedRequests, 2)
            // Another diagnostic snapshot still does not alter rejectedRequests.
            @Expect(ledger.snapshot().rejectedRequests, 2)
        } finally {
            first.fail()
        }
        @Expect(ledger.snapshot().activeRequests, 0)
        @Expect(ledger.snapshot().rejectedRequests, 2)
    }.await()
}
