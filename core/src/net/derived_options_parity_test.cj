/* Adapted from Wirestack d496a242 src/internal/transport/operation_context_test.cj
 * (Apache-2.0). Oros composes cancellation and keeps tracing out of IOOptions. */
package oros.net

import oros.concurrent.CancellationSource
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.testing.ManualClock
import oros.time.{Clock, MonotonicInstant}
import std.net.IPSocketAddress
import std.unittest.*
import std.unittest.testmacro.*

private class BudgetLookup <: Resolver {
    let time = ManualClock()
    var observed: ?MonotonicInstant = None
    public prop clock: Clock { get() { time } }
    public func resolve(_: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(time)
        observed = options.deadline
        [IPSocketAddress("192.0.2.8", port)]
    }
}

@Test
func derivedDeadlinesAndIndependentObserversPreserveCallerState(): Unit {
    let resolver = BudgetLookup()
    let now = resolver.time.now()
    let source = CancellationSource()
    let parent = IOOptions(deadline: Some(now + 24 * Duration.hour), token: source.token)
    let relative = parent.withTimeout(Duration.second, resolver.clock)
    let absolute = parent.withEarlierDeadline(now + 2 * Duration.second)
    let events = NetworkEventBuffer()
    let trace = NetworkTraceContext("request-2", spanId: "headers")
    let observer = NetworkObserver(events, requestId: Some(2), trace: Some(trace))
    let query = { budget: IOOptions, sink: ?NetworkObserver =>
        resolveEndpoints("peer.example.test", 443, Some<Resolver>(resolver), NetworkTimeoutPolicy(),
            options: budget, observer: sink)
    }
    let plain = query(parent, None)
    @Expect(events.drain().isEmpty() && resolver.observed == Some(now + 24 * Duration.hour))
    @Expect(query(relative, Some(NetworkObserver(events))), plain)
    let anonymous = events.drain()
    @Assert(anonymous.size, 2)
    @Expect(anonymous[0].trace.isNone() && anonymous[1].trace.isNone())
    @Expect(resolver.observed, Some(now + Duration.second))
    @Expect(query(absolute, Some(observer)), plain)
    @Expect(resolver.observed, Some(now + 2 * Duration.second))
    @Expect(query(parent, Some(observer)), plain)
    @Expect(resolver.observed, parent.deadline)
    let traced = events.drain()
    @Assert(traced.size, 4)
    for (event in traced) {
        @Expect(event.requestId == Some(2) && event.trace.getOrThrow().traceId == "request-2")
        @Expect(event.trace.getOrThrow().spanId, "headers")
    }
    source.cancel()
    for (budget in [parent, relative, absolute]) {
        @Expect(@AssertThrows[IOException](query(budget, Some(observer))).kind, IOErrorKind.Cancelled)
    }
    @Expect(events.drain().isEmpty())
}

@Test
func addingCancellationCannotReplaceTheOriginalOwner(): Unit {
    for (callerFirst in [false, true]) {
        let clock = ManualClock()
        let caller = CancellationSource()
        let owner = CancellationSource()
        let base = IOOptions(token: caller.token, deadline: Some(clock.now() + Duration.second))
        base.withAdditionalCancellation(owner.token, { child =>
            @Expect(child.deadline == base.deadline && !child.token.isCancellationRequested)
            if (callerFirst) { caller.cancel() } else { owner.cancel() }
            @Expect(child.token.isCancellationRequested && base.token.isCancellationRequested == callerFirst)
            @Expect(@AssertThrows[IOException](child.checkActive(clock)).kind, IOErrorKind.Cancelled)
        })
        @Expect(base.deadline, Some(clock.now() + Duration.second))
        if (!callerFirst) { base.checkActive(clock) }
    }
}
