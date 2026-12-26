/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/resolver/bounded_backend_test.cj. Oros charges live requests,
 * including queued work, through ack. Use a real worker and no timing oracle. */
package oros_resolver_example

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOOptions}
import oros_linux.net.resolver.LinuxSystemResolver
import std.net.IPSocketAddress
import std.unittest.testmacro.*

// Scalar-only test ABI. The controller waits outside the production locks;
// a failed rendezvous is an error, never a proof of queue occupancy.
foreign {
    func ol_retirement_arm(): Unit
    func ol_retirement_wait(): Int32
    func ol_retirement_resume(): Unit
    func ol_queue_wait_submitted(target: Int32): Int32
    func ol_resolver_test_lookup_calls(): Int64
}

private func exerciseQueue(resolver: LinuxSystemResolver, cancel: Bool, accepted: Int32): Unit {
    let before = unsafe { ol_resolver_test_lookup_calls() }
    let source = CancellationSource()
    unsafe { ol_retirement_arm() }
    let first = spawnScoped { resolver.resolve("192.0.2.10", 80, options: IOOptions()) }
    let second = try {
        require(unsafe { ol_retirement_wait() } == 1, "first worker did not enter the gate")
        let pending = spawnScoped {
            let options = IOOptions(token: source.token)
            if (cancel) {
                expectIO(IOErrorKind.Cancelled, 0, { => resolver.resolve("192.0.2.11", 81, options: options); () })
            } else {
                let result = resolver.resolve("192.0.2.11", 81, options: options)
                require(result == [IPSocketAddress("192.0.2.11", 81)], "second answer lost its identity")
            }
        }
        require(unsafe { ol_queue_wait_submitted(accepted) } == 1, "second request was not submitted")
        if (cancel) { source.cancel() }
        spawnScoped {
            expectIO(IOErrorKind.Busy, 0, { => resolver.resolve("192.0.2.12", 82, options: IOOptions()); () })
        }.await()
        let held = resolver.resourceSnapshot()
        require(held.activeQueries == 2 && held.queuedQueries == 1 && held.runningWork == 1,
            "queue did not retain the only waiting slot")
        require(pending.tryAwait().isNone() && first.tryAwait().isNone(), "published before worker release")
        pending
    } finally { unsafe { ol_retirement_resume() } }
    require(first.await() == [IPSocketAddress("192.0.2.10", 80)], "first answer changed")
    second.await()
    let expected: Int64 = if (cancel) { 1 } else { 2 }
    require(unsafe { ol_resolver_test_lookup_calls() } == before + expected, "unexpected getaddrinfo count")
    let drained = resolver.resourceSnapshot()
    require(drained.activeQueries == 0 && drained.runningWork == 0 && drained.queuedQueries == 0, "slot leaked")
}

@Test
func boundedResolverRejectsOverflowAndRetiresQueuedStops(): Unit {
    let resolver = LinuxSystemResolver(requestCapacity: 2, workerCount: 1)
    try {
        exerciseQueue(resolver, false, 2)
        require(resolver.resourceSnapshot().rejectedQueries == 1, "missing first refusal")
        exerciseQueue(resolver, true, 4)
        require(resolver.resourceSnapshot().rejectedQueries == 2, "queued stop changed refusal count")
        let result = spawnScoped { resolver.resolve("192.0.2.12", 82, options: IOOptions()) }.await()
        require(result == [IPSocketAddress("192.0.2.12", 82)], "could not reuse rejected endpoint")
    } finally { resolver.shutdown() }
}

@Test
func resolverBoundsCoverTheWholeLiveSetNotJustWaiters(): Unit {
    for (workers in [0i32, 33i32]) {
        @AssertThrows[IllegalArgumentException](LinuxSystemResolver(workerCount: workers).shutdown())
    }
    for (capacity in [0, 65537]) {
        @AssertThrows[IllegalArgumentException](LinuxSystemResolver(requestCapacity: capacity).shutdown())
    }
    for (capacity in [1025, 65536]) {
        let resolver = LinuxSystemResolver(requestCapacity: capacity, workerCount: 1)
        try {
            let result = spawnScoped { resolver.resolve("192.0.2.1", 80, options: IOOptions()) }.await()
            require(result == [IPSocketAddress("192.0.2.1", 80)], "in-range capacity was unusable")
        } finally { resolver.shutdown() }
    }
}
