package oros_consumer

import oros.concurrent.spawnScoped
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{DnsAddressFamily, NetworkErrorCode, NetworkIOException, NetworkPhase, Resolver}
import oros_linux.net.resolver.LinuxSystemResolver
import std.net.{IPAddress, IPSocketAddress, IPv6Address}

func verifyResolverResultStatus(): Unit {
    spawnScoped {
        let resolver = LinuxSystemResolver(requestCapacity: 1, workerCount: 1, maxAddresses: 4)
        try {
            let initial = resolver.resourceSnapshot()
            let other = LinuxSystemResolver(requestCapacity: 1, workerCount: 1)
            try {
                require(initial.isLive && initial.ownerId > 0 && initial.ownerId != other.resourceSnapshot().ownerId,
                    "system resolver owners must be distinct")
            } finally { other.shutdown() }
            for ((host, expected) in [("absent", "name"), ("empty", "no-data"), ("later", "temporary"),
                ("family", "family"), ("system", "system"), ("other", "unknown")]) {
                let error = try {
                    let _ = resolver.resolve("${host}.oros-resolver.test", 443, options: IOOptions())
                    throw IllegalStateException("resolver returned an address for ${expected}")
                } catch (failure: IOException) { failure }
                let report = resolverStatusReport(error, expected)
                println("[resolver-status] ${expected} native=${error.nativeStatus} system=${report}")
            }
            verifyOrderedSystemResults(resolver)
            verifyDetailedLocalhost(resolver)
            let idle = resolver.resourceSnapshot()
            require(idle.isLive && idle.ownerId == initial.ownerId && idle.sampledAt >= initial.sampledAt &&
                idle.runningWork == 0 && idle.queuedQueries == 0 && idle.activeQueries == 0 &&
                idle.cacheEntries == 0 && idle.rejectedQueries == 0, "localhost resource snapshot was not idle")
            resolver.shutdown()
            let last = resolver.resourceSnapshot()
            require(!last.isLive && last.ownerId == initial.ownerId && last.activeQueries == 0 &&
                last.sampledAt >= idle.sampledAt, "resolver did not freeze after drain")
            resolver.shutdown()
            verifyClosedSystemResolver(resolver)
            require(resolver.resourceSnapshot().sampledAt == last.sampledAt, "historical time changed")
            println("[resolver-detail] distinct-owners localhost=idle shutdown=frozen")
        } finally { resolver.shutdown() }
    }.await()
}

private func verifyOrderedSystemResults(resolver: LinuxSystemResolver): Unit {
    let host = "all.oros-resolver.test"
    let port = 32768u16
    let v4 = IPSocketAddress(IPAddress.parse("192.0.2.10"), port)
    let v6 = IPSocketAddress(IPAddress.parse("2001:db8::10"), port)
    let both = resolver.resolveDetailed(host, port)
    require(both.queriedHost == host && both.expiresAt.isNone() &&
        both.addresses == [v6, v4] && both.duplicatesRemoved == 1, "resolver lost system order or diagnostics")
    let snapshot = both.addresses
    snapshot[0] = v4
    let ordinary: Resolver = resolver
    require(both.addresses == [v6, v4] && ordinary.resolve(host, port, options: IOOptions()) == [v6, v4],
        "detailed results alias their snapshots or ordinary resolution disagrees")
    let one = resolver.resolveDetailed(host, port, maxResults: Some(1))
    let two = resolver.resolveDetailed(host, port, maxResults: Some(2))
    require(one.addresses == [v6] && one.duplicatesRemoved == 0 &&
        two.addresses == [v6, v4] && two.duplicatesRemoved == 1, "duplicates took a unique endpoint slot")
    require(resolver.resolveDetailed(host, port, family: DnsAddressFamily.Ipv4).addresses == [v4] &&
        resolver.resolveDetailed(host, port, family: DnsAddressFamily.Ipv6).addresses == [v6],
        "resolver admitted an endpoint outside the requested family")
    let scoped = resolver.resolveDetailed("scopes.oros-resolver.test", port)
    let local = (IPAddress.parse("fe80::1") as IPv6Address).getOrThrow()
    let endpoints = scoped.addresses
    require(endpoints == [IPSocketAddress(local.scope(7u32), port), IPSocketAddress(local.scope(9u32), port)] &&
        scoped.duplicatesRemoved == 1, "IPv6 scopes did not remain distinct")
    require((endpoints[0].address as IPv6Address).getOrThrow().scopeId == Some(7u32) &&
        (endpoints[1].address as IPv6Address).getOrThrow().scopeId == Some(9u32), "IPv6 scope IDs were not preserved")
    println("[resolver-detail] ordered=v6,v4 duplicate=1 prefix=1,2 scopes=7,9 snapshot=owned")
    for (limit in [-1i32, 0i32, 33i32]) {
        let rejected = try { let _ = resolver.resolveDetailed(host, port, maxResults: Some(limit)); false }
            catch (_: IllegalArgumentException) { true }
        require(rejected, "invalid result limit entered the resolver")
    }
    let capped = try { let _ = resolver.resolveDetailed(host, port, maxResults: Some(5)); false }
        catch (error: IOException) { error.kind == IOErrorKind.LimitExceeded && error.nativeStatus == 7 }
    require(capped, "detailed lookup exceeded the engine's configured result limit")
}

private func verifyDetailedLocalhost(resolver: LinuxSystemResolver): Unit {
    let local = resolver.resolveDetailed("localhost", 32768)
    let v4 = IPAddress.parse("127.0.0.1")
    let v6 = IPAddress.parse("::1")
    let endpoints = local.addresses
    require(local.queriedHost == "localhost" && local.expiresAt.isNone() && !endpoints.isEmpty() &&
        endpoints.all({ endpoint => endpoint.port == 32768 && (endpoint.address == v4 || endpoint.address == v6) }),
        "resolver slot did not recover for the actual localhost lookup")
    println("[resolver-detail] localhost=loopback queried-host=localhost expiration=absent")
}

private func verifyClosedSystemResolver(resolver: LinuxSystemResolver): Unit {
    let host = "all.oros-resolver.test"
    let badWorker = rejectsResolverLimit({ => LinuxSystemResolver(workerCount: 0) })
    let badCapacity = rejectsResolverLimit({ => LinuxSystemResolver(requestCapacity: 0) })
    let badAddresses = rejectsResolverLimit({ => LinuxSystemResolver(maxAddresses: 33) })
    require(badWorker && badCapacity && badAddresses, "system resolver accepted invalid constructor bounds")
    let closed = try { let _ = resolver.resolveDetailed(host, 80); false }
        catch (error: IOException) { error.kind == IOErrorKind.Closed && error.transferred == 0 && error.nativeStatus == 0 }
    let ordinary = try { let _ = resolver.resolve(host, 80, options: IOOptions()); false }
        catch (error: IOException) { error.kind == IOErrorKind.Closed && error.transferred == 0 && error.nativeStatus == 0 }
    require(closed && ordinary, "shutdown did not seal both query entry points")
    println("[resolver-detail] bounds=invalid-app-and-engine shutdown=repeat closed=both")
}

private func rejectsResolverLimit(open: () -> LinuxSystemResolver): Bool {
    try { open().shutdown(); false } catch (_: IllegalArgumentException) { true }
}

private func resolverStatusReport(error: IOException, expected: String): Int32 {
    require(error.kind == IOErrorKind.Other && error.transferred == 0, "resolver failure fabricated progress")
    if (expected == "unknown") {
        require(!(error is NetworkIOException), "unknown libc code gained a stable classification")
        return 0
    }
    let typed = (error as NetworkIOException).getOrThrow()
    let phase = if (let NetworkPhase.Dns <- typed.phase) { true } else { false }
    let actual = match (typed.code) {
        case NetworkErrorCode.NameNotFound => "name"
        case NetworkErrorCode.NoData => "no-data"
        case NetworkErrorCode.TemporaryFailure => "temporary"
        case NetworkErrorCode.UnsupportedFamily => "family"
        case NetworkErrorCode.SystemFailure => "system"
        case _ => "unclassified"
    }
    require(phase && actual == expected && typed.endpoints.isNone(), "resolver failure classification differs")
    if (actual == "system") {
        require(typed.causes.size == 1, "getaddrinfo system errno was lost")
        return (typed.causes[0] as IOException).getOrThrow().nativeStatus
    }
    require(typed.causes.isEmpty(), "resolver invented an unobserved secondary error")
    0
}
