/*
 * Focused D-028/D-029 pool-configuration cases for the existing HTTP/2 pool.
 *
 * These use the real `Http2Client` roster, the real prepared-binding rules and
 * a dialer that never opens a socket: every assertion is about admission and
 * publication ownership, not about a TLS engine. A route that must not dial has
 * a dialer that records the attempt and fails, so "zero dial" is observable.
 */
package oros.http

@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.net.{Resolver, TcpConnection, TcpDialer}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.sync.AtomicInt64
@When[test]
import std.unittest.testmacro.*

@When[test]
private class H2PoolConfigDialer <: TcpDialer & Resolver {
    let dials = AtomicInt64(0)
    let lookups = AtomicInt64(0)

    public prop clock: Clock { get() { SystemClock() } }

    public func resolve(_: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        lookups.fetchAdd(1)
        [IPSocketAddress("192.0.2.9", port)]
    }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        options.checkActive(clock)
        dials.fetchAdd(1)
        throw IllegalStateException("a sealed or unstarted pool plan must not dial")
    }
}

@When[test]
private func h2PoolRawRoute(dialer: H2PoolConfigDialer, noProxy!: Array<String> = []): HttpRoute {
    HttpRoute(HttpCleartextAssembly(dialer, resolver: Some<Resolver>(dialer)),
        proxy: Some(HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8080),
            noProxy: NoProxyPolicy(noProxy))))
}

@When[test]
private func h2PoolBinding(role: HttpClientSecurityRole, version: UInt64,
    pin!: HttpClientSecurityPin): HttpClientSecurityBinding {
    HttpClientSecurityBinding(role, version, pin, pin.release,
        { _, wire, _, _, _ => HttpAuthenticatedSelection.Http2(wire) })
}

@When[test]
@Test
func preparedH2PoolRefusesAForeignRoleAndReturnsItsProvisionalPin(): Unit {
    let dialer = H2PoolConfigDialer()
    let route = h2PoolRawRoute(dialer)
    let wrong = HttpClientSecurityPins().reserve()
    let failure = @AssertThrows[IllegalArgumentException](Http2Client(route,
        h2PoolBinding(HttpClientSecurityRole.Adaptive, 1u64, pin: wrong)))
    @Expect(failure.message.contains("role"))
    // A refused candidate releases only its provisional reservation.
    @Expect(wrong.isReturned)

    let http1 = HttpClientSecurityPins().reserve()
    let _ = @AssertThrows[IllegalArgumentException](
        Http2Client(route, h2PoolBinding(HttpClientSecurityRole.Http1, 1u64, pin: http1),
            HttpClientSecurityRole.Http1))
    @Expect(dialer.dials.load(), 0)
    @Expect(dialer.lookups.load(), 0)
}

@When[test]
@Test
func tlsRotationRefusalsPreserveTheIncumbentGeneration(): Unit {
    let dialer = H2PoolConfigDialer()
    let route = h2PoolRawRoute(dialer)
    let incumbent = HttpClientSecurityPins().reserve()
    let client = Http2Client(route, h2PoolBinding(HttpClientSecurityRole.Http2, 1u64, pin: incumbent))
    try {
        // An equal context version cannot replace the deployed generation.
        let stale = HttpClientSecurityPins().reserve()
        @AssertThrows[IllegalArgumentException](
            client.rotateTls(h2PoolBinding(HttpClientSecurityRole.Http2, 1u64, pin: stale)))
        @Expect(stale.isReturned && !incumbent.isReturned)

        // A caller stop already visible at the public entry refuses before
        // submission: the candidate was never claimed, so the caller still
        // owns it and the incumbent generation is untouched.
        let stopped = HttpClientSecurityPins().reserve()
        let cancel = CancellationSource()
        cancel.cancel()
        let refused = @AssertThrows[IOException](client.rotateTls(
            h2PoolBinding(HttpClientSecurityRole.Http2, 2u64, pin: stopped),
            options: IOOptions(token: cancel.token)))
        @Expect(refused.kind == IOErrorKind.Cancelled)
        @Expect(!stopped.isReturned)
        @Expect(!incumbent.isReturned)
        stopped.release()
        @Expect(stopped.isReturned)

        // The same pool still accepts a real successor, and only that
        // publication retires the incumbent binding.
        let successor = HttpClientSecurityPins().reserve()
        let publication = client.rotateTls(h2PoolBinding(HttpClientSecurityRole.Http2, 3u64, pin: successor))
        publication.checkCleanup()
        @Expect(publication.generation == 2u64 && publication.contextVersion == 3u64)
        @Expect(publication.previous.isRetired)
        @Expect(incumbent.isReturned && !successor.isReturned)
        @Expect(dialer.dials.load(), 0)
    } finally {
        spawnScoped { client.close() }.await()
    }
}

@When[test]
@Test
func unusedPreparedH2PinRetiresBeforeTheWholePoolReceiptCanSucceed(): Unit {
    for (mode in [HttpPoolRetirementMode.Graceful, HttpPoolRetirementMode.SecurityReplacement]) {
        let dialer = H2PoolConfigDialer()
        let pin = HttpClientSecurityPins().reserve()
        let client = Http2Client(h2PoolRawRoute(dialer), h2PoolBinding(HttpClientSecurityRole.Http2, 1u64, pin: pin))
        let options = IOOptions().withTimeout(Duration.second, dialer.clock)
        try {
            @Expect(!pin.isReturned)
            let receipt = client.retireGeneration(mode, options: options)
            @Expect(pin.isReturned && receipt.isRetired)
            receipt.awaitRetired(options: options)
            let escalation = client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement, options: options)
            @Expect(refEq(receipt, escalation) && receipt.isRetired)
            @Expect(dialer.lookups.load(), 0)
            @Expect(dialer.dials.load(), 0)
        } finally { client.close() }
    }
}

@When[test]
@Test
func gracefulH2RetirementKeepsOnlyTheOriginalSecurePlanPin(): Unit {
    for (secure in [false, true]) {
        let dialer = H2PoolConfigDialer()
        let pin = HttpClientSecurityPins().reserve()
        let client = Http2Client(h2PoolRawRoute(dialer), h2PoolBinding(HttpClientSecurityRole.Http2, 1u64, pin: pin))
        let origin = HttpOrigin.parse(if (secure) { "https://example.test/" } else { "http://example.test/" })
        let options = IOOptions().withTimeout(Duration.second, dialer.clock)
        try {
            let receipt = client.withResolverPlan(origin, { original =>
                let retiring = spawnScoped {
                    client.retireGeneration(HttpPoolRetirementMode.Graceful, options: options)
                }.await()
                @Expect(!retiring.isRetired)
                @Expect(pin.isReturned, !secure)
                if (secure) {
                    @Expect(!original.sealed)
                    pin.requireActive()
                }
                let refused = @AssertThrows[IOException](client.openRequest("https://later.example.test/", "GET",
                    options: options))
                @Expect(refused.kind == IOErrorKind.Closed && refused.transferred == 0)
                retiring
            })
            receipt.awaitRetired(options: options)
            @Expect(pin.isReturned && receipt.isRetired)
            @Expect(dialer.lookups.load(), 0)
            @Expect(dialer.dials.load(), 0)
        } finally { client.close() }
    }
}

@When[test]
@Test
func wholeH2RetirementReportsTheExactFailedBindingReleaseWithoutClaimingSuccess(): Unit {
    for (mode in [HttpPoolRetirementMode.Graceful, HttpPoolRetirementMode.SecurityReplacement]) {
        let dialer = H2PoolConfigDialer()
        let pin = HttpClientSecurityPins().reserve()
        let primary = IOException(IOErrorKind.Faulted, 0, nativeStatus: 83)
        let releases = AtomicInt64(0)
        let binding = HttpClientSecurityBinding(HttpClientSecurityRole.Http2, 1u64, pin, { =>
            releases.fetchAdd(1)
            throw primary
        }, { _, wire, _, _, _ => HttpAuthenticatedSelection.Http2(wire) })
        let client = Http2Client(h2PoolRawRoute(dialer), binding)
        let options = IOOptions().withTimeout(Duration.second, dialer.clock)
        try {
            let receipt = client.retireGeneration(mode, options: options)
            @Expect(!receipt.isRetired && !pin.isReturned)
            let failure = @AssertThrows[IOException](receipt.awaitRetired(options: options))
            @Expect(refEq(primary, failure))
            let repeat = client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement, options: options)
            @Expect(refEq(repeat, receipt) && !receipt.isRetired)
            let close = @AssertThrows[IOException](client.close())
            @Expect(refEq(primary, close))
            @Expect(releases.load(), 1)
            @Expect(dialer.dials.load(), 0)
        } finally { pin.release() }
    }
}

@When[test]
@Test
func securityGenerationDeniesAGrantedUnstartedStartWithoutDialing(): Unit {
    let dialer = H2PoolConfigDialer()
    let route = h2PoolRawRoute(dialer)
    let pin = HttpClientSecurityPins().reserve()
    let client = Http2Client(route, h2PoolBinding(HttpClientSecurityRole.Http2, 1u64, pin: pin))
    let published = [None<HttpPoolRetirement>]
    try {
        // Pause after the plan was granted but before the managed TCP dial.
        client.beforeGrantedStartForTest = { =>
            // A retirement cannot be driven from the grant's own participant.
            published[0] = Some(spawnScoped {
                client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement)
            }.await())
        }
        let denied = spawnScoped {
            @AssertThrows[IOException](client.openRequest("https://origin.example.test/", "GET"))
        }.await()
        @Expect(denied.kind == IOErrorKind.Closed && denied.transferred == 0)
        let receipt = published[0].getOrThrow()
        spawnScoped { receipt.awaitRetired() }.await()
        @Expect(receipt.isRetired)
        // Nothing started, so no lookup, dial or factory ran and no slot was
        // left charged by the denied grant.
        @Expect(dialer.lookups.load(), 0)
        @Expect(dialer.dials.load(), 0)
        @Expect(client.observationSnapshot().connecting, 0)
    } finally {
        client.beforeGrantedStartForTest = None
        spawnScoped { client.close() }.await()
    }
}

@When[test]
@Test
func securityResolverReplacementSealsOnlyItsOwnLeg(): Unit {
    let dialer = H2PoolConfigDialer()
    let route = h2PoolRawRoute(dialer, noProxy: ["direct.example.test"])
    let pin = HttpClientSecurityPins().reserve()
    let client = Http2Client(route, h2PoolBinding(HttpClientSecurityRole.Http2, 1u64, pin: pin))
    try {
        let grace = client.rotateResolver(dialer, side: HttpDnsRoute.Proxy)
        grace.checkCleanup()
        let securable = client.rotateResolver(dialer, side: HttpDnsRoute.Proxy,
            mode: HttpPoolRetirementMode.SecurityReplacement)
        securable.checkCleanup()
        @Expect(securable.generation == grace.generation + 1)
        @Expect(securable.previous.isRetired)

        // The replacement published a usable successor: it is not sealed by
        // the stop that went to the displaced leg, so a new proxied request
        // plans and dials on the new generation exactly once.
        let viaProxy = spawnScoped {
            try { client.openRequest("http://via-proxy.example.test/", "GET") } catch (_: Exception) {}
        }.await()
        @Expect(dialer.dials.load(), 1)

        // The direct leg is orthogonal: it keeps its own captured pair and
        // reaches its own lookup and dial without touching the proxy leg.
        let direct = spawnScoped {
            try { client.openRequest("http://direct.example.test/", "GET") } catch (_: Exception) {}
        }.await()
        @Expect(dialer.lookups.load() > 0)
        @Expect(dialer.dials.load(), 2)
    } finally {
        spawnScoped { client.close() }.await()
    }
}
