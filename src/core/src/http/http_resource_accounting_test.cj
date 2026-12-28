/* Adapted from Wirestack d496a242 src/internal/http_resource_budget_test.cj (Apache-2.0).
 * A route is the actual pure proxy selection, not a caller-provided owner label. */
package oros.http

@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{IOException, IOErrorKind, IOOptions}
@When[test]
import oros.net.{TcpConnection, TcpDialer}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.sync.Monitor
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
func httpAllocationError(): OutOfMemoryError {
    // Observing only .size lets -O2 replace the allocation with Int64.Max.
    try {
        let _ = blackBox(Array<Byte>(Int64.Max, repeat: 0))
        throw IllegalStateException("Expected allocation refusal")
    } catch (error: OutOfMemoryError) { error }
}

@When[test]
private class AccountingDialer <: TcpDialer {
    let time = ManualClock()
    public prop clock: Clock { get() { time } }
    public func connect(_: IPSocketAddress, options!: IOOptions): TcpConnection {
        throw IllegalStateException("Budget selection must not dial")
    }
}

@When[test]
@Test
class HttpResourceAccountingTest {
    private let dialer = AccountingDialer()
    private let direct = HttpRoute(HttpCleartextAssembly(dialer))
    private let alpha = HttpOrigin.parse("https://ALPHA.example/private?key=private")
    private let beta = HttpOrigin.parse("https://beta.example/")
    private let a = HttpResourceKey(alpha, direct)
    private let b = HttpResourceKey(beta, direct)
    private let options = IOOptions()

    private func via(endpoint: String): HttpRoute {
        HttpRoute(HttpCleartextAssembly(dialer), proxy: Some(HttpProxyConfig(
            HttpProxyEndpoint.hostname(endpoint, 3128u16), noProxy: NoProxyPolicy(["beta.example"]))))
    }

    private func limited(owners!: Int64 = 8): HttpAdmissionGroup {
        let two = HttpResourceCaps(2, 2, 1)
        HttpAdmissionGroup(HttpResourcePolicy(HttpResourceCaps(3, 2, 1), two, two, owners), 1)
    }

    @TestCase
    func routeOriginAndInstanceCapsCoverConnectionsRequestsAndStreams(): Unit {
        let group = limited()
        let proxy = via("proxy.example")
        let ap = HttpResourceKey(alpha, proxy)
        @Expect(b == HttpResourceKey(beta, proxy))
        let other = HttpResourceKey(alpha, via("other.example"))
        let gamma = HttpResourceKey(HttpOrigin.parse("https://gamma.example/"), direct)
        let connection = HttpResourceKind.Connection
        let one = group.reserveResource(a, connection, options).getOrThrow()
        @Expect(group.reserveResource(a, connection, options).isNone())
        let two = group.reserveResource(ap, connection, options).getOrThrow()
        @Expect(group.reserveResource(other, connection, options).isNone())
        let three = group.reserveResource(b, connection, options).getOrThrow()
        @Expect(group.reserveResource(gamma, connection, options).isNone())
        let request = group.reserveResource(a, HttpResourceKind.Request, options).getOrThrow()
        @Expect(group.reserveResource(a, HttpResourceKind.Request, options).isNone())
        let proxyRequest = group.reserveResource(ap, HttpResourceKind.Request, options).getOrThrow()
        @Expect(group.reserveResource(b, HttpResourceKind.Request, options).isNone())
        let stream = group.reserveResource(a, HttpResourceKind.Stream, options).getOrThrow()
        @Expect(group.reserveResource(a, HttpResourceKind.Stream, options).isNone())
        let proxyStream = group.reserveResource(ap, HttpResourceKind.Stream, options).getOrThrow()
        @Expect(group.reserveResource(b, HttpResourceKind.Stream, options).isNone())
        let reserved = group.resourceSnapshot().getOrThrow()
        @Expect(reserved.total.reservedConnections == 3 && reserved.total.activeConnections == 0)
        @Expect(reserved.total.reservedStreams == 2 && reserved.total.activeStreams == 0)
        @Expect(reserved.total.highWaterConnections == 3 && reserved.total.highWaterStreams == 2)
        for (charge in [one, two, three, stream, proxyStream]) { charge.activate(); charge.activate() }
        let live = group.resourceSnapshot().getOrThrow()
        @Expect(live.sampledAt >= reserved.sampledAt && live.origins.size == 2 && live.routes.size == 3)
        @Expect(live.total.activeConnections == 3 && live.total.reservedConnections == 0)
        @Expect(live.total.activeRequests == 2 && live.total.highWaterRequests == 2)
        @Expect(live.total.activeStreams == 2 && live.total.reservedStreams == 0)
        var found = false
        for (row in live.routes) {
            if (row.origin == "https://alpha.example:443" && row.proxy.isNone()) {
                found = row.counts.activeConnections == 1 && row.counts.activeRequests == 1 &&
                    row.counts.activeStreams == 1
            }
        }
        @Expect(found)
        one.release()
        one.release()
        @Expect(group.resourceSnapshot().getOrThrow().total.activeConnections, 2)
        group.reserveResource(a, connection, options).getOrThrow().release()
        for (charge in [two, three, request, proxyRequest, stream, proxyStream]) { charge.release() }
        let end = group.resourceSnapshot().getOrThrow()
        @Expect(end.routes.isEmpty() && end.origins.isEmpty())
        @Expect(end.total.activeConnections + end.total.activeRequests + end.total.activeStreams, 0)
        @Expect(live.total.activeRequests == 2 && end.total.highWaterConnections == 3)
    }

    @TestCase
    func ownerReclaimNeedsEveryPhysicalSlotAndNoOtherClaim(): Unit {
        let caps = HttpResourceCaps(4, 4, 4)
        let group = HttpAdmissionGroup(HttpResourcePolicy(caps, caps, caps, 1), 0)
        let first = group.reserveResource(a, HttpResourceKind.Connection, options).getOrThrow()
        let last = group.reserveResource(a, HttpResourceKind.Connection, options).getOrThrow()
        first.activate()
        last.activate()
        let at = dialer.time.now()
        let candidates = [HttpIdleCandidate(2, first, at, false), HttpIdleCandidate(5, last, at, false)]
        let request = HttpResourceKind.Request
        @Expect(group.selectIdle(b, request, options, candidates[0..1]).isNone())
        let other = group.reserveResource(a, request, options).getOrThrow()
        @Expect(group.selectIdle(b, request, options, candidates).isNone())
        other.release()
        @Expect(group.selectIdle(b, request, options, candidates).getOrThrow() == [2, 5])
        first.release()
        @Expect(group.reserveResource(b, request, options).isNone())
        last.release()
        let admitted = group.reserveResource(b, request, options).getOrThrow()
        @Expect(group.resourceSnapshot().getOrThrow().routes[0].origin, "https://beta.example:443")
        admitted.release()
    }

    @TestCase
    func snapshotMutationAndUnrelatedPressureCannotChangeAnOwner(): Unit {
        let group = limited()
        let first = group.reserveResource(a, HttpResourceKind.Connection, options).getOrThrow()
        let second = group.reserveResource(b, HttpResourceKind.Connection, options).getOrThrow()
        first.activate()
        second.activate()
        let old = group.resourceSnapshot().getOrThrow()
        old.routes[0] = old.routes[1]
        old.origins[0] = old.origins[1]
        let fresh = group.resourceSnapshot().getOrThrow()
        @Expect(fresh.routes[0].origin != fresh.routes[1].origin)
        @Expect(fresh.origins[0].origin != fresh.origins[1].origin)
        let at = dialer.time.now()
        let slots = [HttpIdleCandidate(1, first, at, false), HttpIdleCandidate(2, second, at, true)]
        @Expect(group.selectIdle(a, HttpResourceKind.Connection, options, slots).getOrThrow() == [1])
        let other = HttpResourceKey(HttpOrigin.parse("https://new.example"), direct)
        @Expect(group.selectIdle(other, HttpResourceKind.Connection, options, slots,
            local: HttpIdleConstraint.PoolFull).getOrThrow() == [2])
        let request = group.reserveResource(a, HttpResourceKind.Request, options).getOrThrow()
        @Expect(group.selectIdle(a, HttpResourceKind.Request, options, slots).isNone())
        request.release()
        first.release()
        second.release()
    }

    @TestCase
    func allocationFailureDoesNotLeaveAnOriginOrConsumeTheLastWaiter(): Unit {
        let group = limited(owners: 1)
        let ticket = group.register(options)
        let fault = httpAllocationError()
        group.failNextResourceInsert = Some(fault)
        let caught = try {
            let _ = group.reserveResource(a, HttpResourceKind.Connection, options, ticket: Some(ticket))
            throw IllegalStateException("Expected the second index insertion to fail")
        } catch (error: OutOfMemoryError) { error }
        let empty = group.resourceSnapshot().getOrThrow()
        @Expect(refEq(caught, fault) && empty.origins.isEmpty() && empty.routes.isEmpty())
        @Expect(empty.total.highWaterConnections == 0 && empty.waiting == 1)
        let next = group.reserveResource(b, HttpResourceKind.Connection, options, ticket: Some(ticket)).getOrThrow()
        ticket.leave()
        @Expect(group.snapshot().waiting, 0)
        next.release()
    }

    @TestCase
    func batchFinishesAllVictimsAndPreservesTheFirstProgramError(): Unit {
        let error = httpAllocationError()
        let order = [0]
        let actions: Array<() -> Unit> = [
            { => order[0] = 1; throw IOException(IOErrorKind.Busy, 0) },
            { => order[0] = order[0] * 10 + 2; throw error },
            { => order[0] = order[0] * 10 + 3; throw IllegalStateException("last") }
        ]
        let caught = try {
            HttpIdleBatch(actions).run()
            throw IllegalStateException("Expected a failed batch")
        } catch (failure: OutOfMemoryError) { failure }
        @Expect(refEq(error, caught) && order[0] == 123)
    }

    @TestCase
    func cancellationDuringReclaimDetachReturnsTicketWithoutEvicting(): Unit {
        let group = limited(owners: 1)
        let clock = BufferClock()
        let ledger = HttpRequestLedger(HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1),
            Monitor(), clock, group: Some(group))
        let claims = [0]
        ledger.bindResources(direct, { _, _, _ => claims[0]++; None<HttpIdleBatch> }, 1)
        let held = group.reserveResource(a, HttpResourceKind.Connection, options).getOrThrow()
        held.activate()
        let active = ledger.acquire(alpha, options)
        let stop = CancellationSource()
        let detached = [-1]
        clock.detached = { =>
            stop.cancel()
            detached[0] = group.snapshot().waiting
        }
        let waiting = spawnScoped {
            ledger.acquire(beta, IOOptions(token: stop.token, deadline: Some(clock.now() + Duration.minute)))
        }
        clock.awaitWaiters(1)
        active.finish(true)
        @Expect(@AssertThrows[IOException](waiting.await()).kind, IOErrorKind.Cancelled)
        @Expect(detached[0] == 0 && claims[0] == 0 && ledger.snapshot().queuedRequests == 0)
        @Expect(group.resourceSnapshot().getOrThrow().total.activeConnections, 1)
        held.release()
    }

    @TestCase
    func failedRecoveryReturnsGroupTicketBeforeDetachingTheSecondAlarm(): Unit {
        for (cleanup in [false, true]) {
            let group = limited(owners: 1)
            let clock = BufferClock()
            let ledger = HttpRequestLedger(HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1),
                Monitor(), clock, group: Some(group))
            let held = group.reserveResource(a, HttpResourceKind.Connection, options).getOrThrow()
            held.activate()
            let fault = IOException(IOErrorKind.Faulted, 0)
            ledger.bindResources(direct, { _, _, _ =>
                if (cleanup) { Some(HttpIdleBatch([{ => throw fault }])) } else { None<HttpIdleBatch> }
            }, 1)
            let active = ledger.acquire(alpha, options)
            let observed = [-1, -1]
            let index = [0]
            clock.detached = { => observed[index[0]] = group.snapshot().waiting; index[0]++ }
            let waiting = spawnScoped {
                ledger.acquire(beta, IOOptions(deadline: Some(clock.now() + Duration.minute)))
            }
            clock.awaitWaiters(1)
            active.finish(true)
            let error = @AssertThrows[IOException](waiting.await())
            if (cleanup) { @Expect(refEq(error, fault)) } else { @Expect(error.kind, IOErrorKind.Busy) }
            @Expect(observed, [1, 0])
            held.release()
        }
    }

    @TestCase
    func busyFromPhysicalCleanupIsNotAQuotaRefusal(): Unit {
        let group = limited(owners: 1)
        let held = group.reserveResource(a, HttpResourceKind.Connection, options).getOrThrow()
        held.activate()
        let ledger = HttpRequestLedger(HttpRequestPolicy(), Monitor(), dialer.clock, group: Some(group))
        let failure = IOException(IOErrorKind.Busy, 0)
        ledger.bindResources(direct, { _, _, _ =>
            Some(HttpIdleBatch([{ => held.release(); throw failure }]))
        }, 1)
        let original = @AssertThrows[IOException](ledger.acquire(beta, options))
        @Expect(refEq(failure, original))
        @Expect(ledger.snapshot().rejectedRequests + ledger.snapshot().queuedRequests, 0)
        @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
        ledger.acquire(beta, options).finish(true)
    }

    @TestCase
    func unmeteredAndInvalidLimitsRemainExplicit(): Unit {
        @Expect(HttpAdmissionGroup(1).resourceSnapshot().isNone())
        for ((total, origins, routes) in [(0, 1, 1), (2, 3, 1), (2, 2, 3), (2, 1, 0), (65537, 1, 1)]) {
            let _ = @AssertThrows[IllegalArgumentException](HttpResourceCaps(total, origins, routes))
        }
        for (owners in [0, 65537]) { let _ = @AssertThrows[IllegalArgumentException](limited(owners: owners)) }
        let group = limited(owners: 65536)
        let charge = group.reserveResource(a, HttpResourceKind.Stream, options).getOrThrow()
        let stop = CancellationSource()
        group.seal()
        stop.cancel()
        let failure = @AssertThrows[IOException](group.reserveResource(a, HttpResourceKind.Stream, options,
            caller: stop.token))
        @Expect(failure.kind, IOErrorKind.Cancelled)
        charge.activate()
        @Expect(group.resourceSnapshot().getOrThrow().total.activeStreams, 1)
        let release = spawnScoped { charge.release() }
        charge.release()
        release.await()
        @Expect(group.resourceSnapshot().getOrThrow().routes.isEmpty())
    }
}
