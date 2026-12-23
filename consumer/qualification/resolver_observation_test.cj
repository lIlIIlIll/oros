/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/resolver/{bounded_backend,resolver_observation,resolver}_test.cj.
 * D-011: neither a stopped observer nor shutdown can retire a live worker. */
package oros_resolver_example

import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{DnsAddressFamily, DnsError, DnsHostsFile, DnsPolicyOptions, HostsFileResolver, ResolverObservation}
import oros_linux.net.resolver.{LinuxSystemResolver, SystemResolverResult}
import std.env.getTempDirectory
import std.fs.{Directory, File, removeIfExists}
import std.net.IPSocketAddress
import std.unittest.*
import std.unittest.testmacro.*

// Scalar counters and condition waits in the isolated controller only. Each
// test runs in a fresh process and always releases the held libc result.
foreign {
    func ol_observation_wait_fence(): Int32
    func ol_observation_corrupt_family(): Unit
    func ol_retirement_matches(submitted: Int32, lists: Int32, retired: Int32, reason: Int32): Int32
    func ol_resolver_test_completed_destroys(): Int64
}

private func historical(resolver: LinuxSystemResolver, owner: Int64, rejected: Int64): Unit {
    let last = resolver.resourceSnapshot()
    @Expect(!last.isLive && last.ownerId == owner && last.rejectedQueries == rejected)
    @Expect(last.activeQueries == 0 && last.queuedQueries == 0 && last.runningWork == 0)
    resolver.shutdown()
    @Expect(resolver.resourceSnapshot().sampledAt == last.sampledAt)
    @Expect(unsafe { ol_resolver_test_completed_destroys() } == 1)
}

@Test
func localhostRetiresOneListAndOneRecordBeforeRepeatedShutdown(): Unit {
    let resolver = LinuxSystemResolver(requestCapacity: 6, workerCount: 2)
    let initial = resolver.resourceSnapshot()
    try {
        let answer = spawnScoped { resolver.resolveDetailed("localhost", 443, maxResults: Some(8)) }.await()
        @Expect(answer.queriedHost == "localhost" && answer.expiresAt.isNone())
        let count = loopbackCount(answer.addresses, 443)
        @Expect(count > 0 && count <= 8)
        let idle = resolver.resourceSnapshot()
        @Expect(idle.isLive && idle.activeQueries == 0 && idle.runningWork == 0 && idle.queuedQueries == 0)
        @Expect(idle.rejectedQueries == 0 && idle.ownerId == initial.ownerId)
        @Expect(unsafe { ol_retirement_matches(1, 1, 1, 0) } == 1)
    } finally { resolver.shutdown() }
    historical(resolver, initial.ownerId, 0)
}

@Test
func corruptNativeFamilyFailsClosedAndReleasesTheOnlyLookupSlot(): Unit {
    let resolver = LinuxSystemResolver(requestCapacity: 1, workerCount: 1)
    try {
        spawnScoped {
            for ((text, family) in [("127.0.0.1", DnsAddressFamily.Ipv4), ("::1", DnsAddressFamily.Ipv6)]) {
                unsafe { ol_observation_corrupt_family() }
                let failure = @AssertThrows[IOException](resolver.resolveDetailed(text, 53, family: family))
                @Expect(failure.kind == IOErrorKind.Faulted && failure.transferred == 0)
                @Expect(failure.causes.size == 1 && failure.causes[0] is IllegalStateException)
                let next = resolver.resolveDetailed(text, 443, family: family)
                @Expect(next.addresses, [IPSocketAddress(text, 443)])
                let sample = resolver.resourceSnapshot()
                @Expect(sample.activeQueries == 0 && sample.queuedQueries == 0 && sample.runningWork == 0)
            }
            @Expect(unsafe { ol_retirement_matches(4, 4, 4, 0) } == 1)
        }.await()
    } finally { resolver.shutdown() }
}

@Test
func negativeResolverCountsAndInvalidLimitsCannotCreateDiagnostics(): Unit {
    for (limit in [0, 65, 1025]) { @AssertThrows[IllegalArgumentException](DnsPolicyOptions(maxResults: limit)) }
    let source = ResolverObservation()
    @AssertThrows[IllegalArgumentException](source.sample(-1, 0, 0, 0))
    @AssertThrows[IllegalArgumentException](source.sample(1, -1, 0, 0))
    @AssertThrows[IllegalArgumentException](source.sample(1, 0, -1, 0))
    @AssertThrows[IllegalArgumentException](source.sample(0, 0, 0, -1))
    let valid = source.sample(3, 1, 2, 4)
    @Expect(valid.activeQueries == 3 && valid.queuedQueries == 1 && valid.runningWork == 2 && valid.cacheEntries == 4)
}

@Test
func managedHeartbeatRunsWhileEightLookupsAreOutstanding(): Unit {
    let resolver = LinuxSystemResolver(requestCapacity: 18, workerCount: 2)
    try {
        unsafe { ol_retirement_arm() }
        let queries = try {
            let pending = Array<ScopeTask<SystemResolverResult>>(8, { i => spawnScoped {
                resolver.resolveDetailed("localhost", UInt16(8000 + i), maxResults: Some(8))
            } })
            require(unsafe { ol_queue_wait_submitted(8) } == 1 && unsafe { ol_retirement_wait() } == 1,
                "missing native submissions or libc result")
            let ticks = spawnScoped {
                var count = 0i64
                for (_ in 0..20) {
                    // Timer-driven work is the workload, never a readiness oracle.
                    sleep(5 * Duration.millisecond)
                    let sample = resolver.resourceSnapshot()
                    require(sample.isLive && sample.activeQueries == 8 && sample.runningWork >= 1 &&
                        sample.runningWork <= 2 && sample.queuedQueries == 8 - sample.runningWork,
                        "lost work during heartbeat")
                    count++
                }
                count
            }
            @Expect(ticks.await(), 20)
            for (query in pending) { @Expect(query.tryAwait().isNone()) }
            pending
        } finally { unsafe { ol_retirement_resume() } }
        for (i in 0..queries.size) {
            @Expect(loopbackCount(queries[i].await().addresses, UInt16(8000 + i)) > 0)
        }
        @Expect(unsafe { ol_retirement_matches(8, 8, 8, 0) } == 1)
    } finally { resolver.shutdown() }
}

private func cancelledLookup(resolver: LinuxSystemResolver, source: CancellationSource): ScopeTask<Unit> {
    spawnScoped {
        expectIO(IOErrorKind.Cancelled, 0, { =>
            resolver.resolve("localhost", 443, options: IOOptions(token: source.token))
            ()
        })
    }
}

private func observeStoppedWork(resolver: LinuxSystemResolver, closing: Bool): Unit {
    let source = CancellationSource()
    unsafe { ol_retirement_arm() }
    let first = cancelledLookup(resolver, source)
    let (second, shutdown) = try {
        require(unsafe { ol_retirement_wait() } == 1, "worker did not hold a libc list")
        let queued = if (closing) { None<ScopeTask<Unit>> } else { Some(cancelledLookup(resolver, source)) }
        if (let Some(_) <- queued) {
            require(unsafe { ol_queue_wait_submitted(2) } == 1, "second lookup did not queue")
            spawnScoped {
                expectIO(IOErrorKind.Busy, 0, { => resolver.resolve("localhost", 443, options: IOOptions()); () })
            }.await()
        }
        source.cancel()
        let stop = if (closing) { Some(spawnScoped { resolver.shutdown() }) } else { None<ScopeTask<Unit>> }
        if (let Some(task) <- stop) {
            require(unsafe { ol_observation_wait_fence() } == 1, "shutdown did not fence admission")
            @Expect(task.tryAwait().isNone())
            spawnScoped {
                expectIO(IOErrorKind.Closed, 0, { => resolver.resolve("localhost", 443, options: IOOptions()); () })
            }.await()
        }
        let held = resolver.resourceSnapshot()
        let waiting = if (closing) { 0i64 } else { 1i64 }
        @Expect(held.isLive && held.runningWork == 1 && held.queuedQueries == waiting)
        @Expect(held.activeQueries == 1 + waiting && held.rejectedQueries == waiting)
        @Expect(first.tryAwait().isNone())
        if (let Some(task) <- queued) { @Expect(task.tryAwait().isNone()) }
        (queued, stop)
    } finally { unsafe { ol_retirement_resume() } }
    first.await()
    if (let Some(task) <- second) { task.await() }
    if (let Some(task) <- shutdown) { task.await() }
}

@Test
func cancelledPairRemainsChargedUntilTheWorkerReturns(): Unit {
    let resolver = LinuxSystemResolver(requestCapacity: 2, workerCount: 1)
    let owner = resolver.resourceSnapshot().ownerId
    try {
        observeStoppedWork(resolver, false)
        let idle = resolver.resourceSnapshot()
        @Expect(idle.isLive && idle.ownerId == owner && idle.rejectedQueries == 1)
        @Expect(idle.activeQueries == 0 && idle.runningWork == 0 && idle.queuedQueries == 0)
        @Expect(unsafe { ol_retirement_matches(2, 1, 2, IOErrorKind.Cancelled.statusCode) } == 1)
    } finally { resolver.shutdown() }
    historical(resolver, owner, 1)
}

@Test
func shutdownCannotFreezeAnOutstandingCancelledLookup(): Unit {
    let resolver = LinuxSystemResolver(requestCapacity: 1, workerCount: 1)
    let owner = resolver.resourceSnapshot().ownerId
    try { observeStoppedWork(resolver, true) } finally { resolver.shutdown() }
    @Expect(unsafe { ol_retirement_matches(1, 1, 1, IOErrorKind.Cancelled.statusCode) } == 1)
    historical(resolver, owner, 0)
}

@Test
func staticFamilyFilterAndPreCancellationUseNoNativeLookups(): Unit {
    let folder = Directory.createTemp(getTempDirectory()).toString()
    try {
        let path = folder + "/hosts"
        File.writeTo(path, "::1 example.test\n127.0.0.1 example.test only.test\n::1 example.test\n".toArray())
        let hosts = DnsHostsFile.load(path: path)
        File.writeTo(path, "192.0.2.1 example.test\n".toArray())
        let resolver = HostsFileResolver(hosts)
        let only = hosts.addresses("example.test", options: DnsPolicyOptions(family: DnsAddressFamily.Ipv4))
        @Expect(only, [IPSocketAddress("127.0.0.1", 443).address])
        @Expect(hosts.addresses("only.test", options: DnsPolicyOptions(family: DnsAddressFamily.Ipv6)).isEmpty())
        let missing = @AssertThrows[DnsError](hosts.lookup("absent.test"))
        let noData = @AssertThrows[DnsError](hosts.lookup("only.test", options: DnsPolicyOptions(family: DnsAddressFamily.Ipv6)))
        @Expect(match (missing.reason) { case NameNotFound => true; case _ => false })
        @Expect(match (noData.reason) { case NoData => true; case _ => false })
        for (failure in [missing, noData]) {
            @Expect(failure.nativeStatus == 0 && failure.transferred == 0 && failure.causes.isEmpty())
            @Expect(!failure.servedFromCache && failure.localAddress.isNone() && failure.nameserver.isNone())
        }
        @AssertThrows[IllegalArgumentException](DnsPolicyOptions(maxResults: 0))
        let source = CancellationSource()
        source.cancel()
        expectIO(IOErrorKind.Cancelled, 0, { =>
            resolver.resolve("example.test", 443, options: IOOptions(token: source.token)); ()
        })
        let answer = resolver.resolve("example.test", 443, options: IOOptions())
        let original = [IPSocketAddress("::1", 443), IPSocketAddress("127.0.0.1", 443)]
        @Expect(answer, original)
        answer[0] = IPSocketAddress("192.0.2.2", 80)
        @Expect(resolver.resolve("example.test", 443, options: IOOptions()), original)
        @Expect(unsafe { ol_resolver_test_lookup_calls() } == 0)
    } finally { removeIfExists(folder, recursive: true) }
}
