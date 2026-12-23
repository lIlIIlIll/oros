/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/http/system_resolver_test.cj and src/internal/resolver/bounded_backend_test.cj.
 * D-011 requires retirement before publication, not a short wall-clock return. */
package oros_resolver_example

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOOptions}
import oros.testing.ManualClock
import oros_linux.net.resolver.LinuxSystemResolver
import std.net.IPSocketAddress
import std.unittest.testmacro.*

// Scalar-only qualification calls. Neither held stage owns a production lock.
// The controller releases both on failure; the test runner bounds the process.
foreign {
    func ol_retirement_arm(): Unit
    func ol_retirement_wait(): Int32
    func ol_retirement_resume(): Unit
    func ol_retirement_advance_to_ack(): Int32
    func ol_retirement_matches(submitted: Int32, lists: Int32, retired: Int32, reason: Int32): Int32
    func ol_resolver_test_completed_destroys(): Int64
}

private func checkHeldStop(resolver: LinuxSystemResolver, clock: ManualClock, kind: IOErrorKind, before: Int32): Unit {
    let source = CancellationSource()
    let options = IOOptions(token: source.token, deadline: Some(clock.now() + Duration.second))
    unsafe { ol_retirement_arm() }
    let task = spawnScoped {
        expectIO(kind, 0, { => resolver.resolveDetailed("192.0.2.1", 443, options: options); () })
        require(unsafe { ol_retirement_matches(before + 1, before + 1, before + 1, kind.statusCode) } == 1,
            "stop published without exactly one list release, acknowledgement and free")
    }
    try {
        require(unsafe { ol_retirement_wait() } == 1, "lookup did not reach the result gate")
        if (kind == IOErrorKind.Cancelled) { source.cancel() }
        clock.advance(Duration.second)
        source.cancel()
        require(unsafe { ol_retirement_matches(before + 1, before, before, kind.statusCode) } == 1,
            "first stop did not win on the live request")
        let held = resolver.resourceSnapshot()
        require(held.activeQueries == 1 && held.runningWork == 1 && held.queuedQueries == 0,
            "stopped worker lost its charge")
        spawnScoped {
            expectIO(IOErrorKind.Busy, 0, { => resolver.resolve("192.0.2.2", 80, options: IOOptions()); () })
        }.await()
        require(task.tryAwait().isNone(), "lookup completed while the worker still held the list")
        require(unsafe { ol_retirement_advance_to_ack() } == 1, "missing completion record")
        let posted = resolver.resourceSnapshot()
        require(posted.activeQueries == 1 && posted.runningWork == 0 && posted.queuedQueries == 0,
            "posted record lost its charge before acknowledgement")
        require(unsafe { ol_retirement_matches(before + 1, before + 1, before, kind.statusCode) } == 1,
            "posted record did not release exactly the libc list")
        require(task.tryAwait().isNone(), "result returned before acknowledgement")
    } finally { unsafe { ol_retirement_resume() } }
    task.await()
    let done = resolver.resourceSnapshot()
    require(done.activeQueries == 0 && done.runningWork == 0 && done.queuedQueries == 0 && clock.pending == 0,
        "retired query retained a slot or alarm")
    let next = spawnScoped { resolver.resolve("192.0.2.2", 81, options: IOOptions()) }.await()
    require(next.size == 1 && next[0] == IPSocketAddress("192.0.2.2", 81), "stale result or lost capacity")
    require(unsafe { ol_retirement_matches(before + 2, before + 2, before + 2, kind.statusCode) } == 1,
        "successor did not retire exactly once")
}

@Test
func systemResolverPublishesOnlyAfterNativeRetirement(): Unit {
    let clock = ManualClock()
    let destroyed = unsafe { ol_resolver_test_completed_destroys() }
    let resolver = LinuxSystemResolver(requestCapacity: 1, workerCount: 1, clock: clock)
    try {
        let source = CancellationSource()
        source.cancel()
        spawnScoped {
            expectIO(IOErrorKind.Cancelled, 0, { =>
                resolver.resolve("localhost", 443, options: IOOptions(token: source.token))
                ()
            })
        }.await()
        require(unsafe { ol_retirement_matches(0, 0, 0, 0) } == 1, "pre-cancelled request reached submit")
        checkHeldStop(resolver, clock, IOErrorKind.Cancelled, 0)
        checkHeldStop(resolver, clock, IOErrorKind.TimedOut, 2)
        require(resolver.resourceSnapshot().rejectedQueries == 2, "missing capacity refusal")
    } finally { resolver.shutdown() }
    resolver.shutdown()
    let last = resolver.resourceSnapshot()
    require(!last.isLive && last.activeQueries == 0 && last.rejectedQueries == 2, "wrong final snapshot")
    require(unsafe { ol_resolver_test_completed_destroys() } == destroyed + 1, "expected one actual destroy")
}
