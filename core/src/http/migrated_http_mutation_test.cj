/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/http/deterministic_fuzz_test.cj. Use the fixed default corpus. */
package oros.http

import oros.concurrent.spawnScoped
import oros.io.IOOptions
import oros.net.{Resolver, TcpConnection, TcpDialer}
import oros.testing.ManualClock
import oros.time.Clock
import std.net.IPSocketAddress
import std.sync.AtomicInt64
import std.unittest.*
import std.unittest.testmacro.*

private func mutateHttpSeeds(seeds: Array<String>, changes: Array<Byte>, check: (String) -> Bool): (Int64, Int64) {
    var accepted = 0
    var rejected = 0
    for (seed in seeds) {
        let bytes = seed.toArray()
        for (index in 0..bytes.size) {
            for (replacement in changes) {
                bytes[index] = replacement
                if (check(String.fromUtf8(bytes))) { accepted++ } else { rejected++ }
            }
            bytes[index] = seed[index]
        }
    }
    (accepted, rejected)
}

private func originText(origin: HttpOrigin): String {
    let scheme = if (origin.isSecure) { "https" } else { "http" }
    "${scheme}://${origin.authority}${origin.requestTarget}"
}

@Test
func mutatedOriginRetainsIdentityAndRequestTarget(): Unit {
    let seeds = ["https://example.com:8443/a/b?q=1", "http://127.0.0.1/path", "https://[2001:db8::1]/"]
    let (accepted, rejected) = mutateHttpSeeds(seeds, [9, 13, 32, 35, 37, 47, 58, 64, 91, 92, 127]) { text =>
        let first = try { HttpOrigin.parse(text) } catch (failure: HttpAssemblyException) {
            @Expect(failure.code == HttpAssemblyErrorCode.InvalidOrigin)
            return false
        }
        let rendered = originText(first)
        let second = HttpOrigin.parse(rendered)
        @Expect(first.sameOrigin(second) && first.host == second.host)
        @Expect(first.requestTarget, second.requestTarget)
        @Expect(originText(second), rendered)
        true
    }
    @Expect(accepted > 20 && rejected > 100)
}

@Test
func mutatedBypassPolicyIsStableAcrossThreeTargets(): Unit {
    let targets = [HttpOrigin.parse("http://example.com:8080/"), HttpOrigin.parse("https://deep.internal.test/"),
        HttpOrigin.parse("https://[2001:db8::1]/")]
    let seeds = ["example.com:8080", "*.internal.test", "[2001:db8::1]:443"]
    let (accepted, rejected) = mutateHttpSeeds(seeds, [9, 32, 35, 42, 47, 58, 64, 91, 93, 127]) { text =>
        let policy = try { NoProxyPolicy([text]) } catch (_: IllegalArgumentException) {
            return false
        }
        let first = targets.map { target => policy.matches(target) }
        for (index in 0..targets.size) { @Expect(policy.matches(targets[index]), first[index]) }
        true
    }
    @Expect(accepted > 0 && rejected > 0 && accepted + rejected > 300)
}

private class MutationRoute <: Resolver & TcpDialer & HttpProxyAuthorizationProvider {
    private let time = ManualClock()
    let attempts = AtomicInt64(0)
    let authorizations = AtomicInt64(0)
    MutationRoute(private let value: String) {}
    public prop clock: Clock { get() { time } }
    public func authorization(_: HttpProxyEndpoint, _: HttpOrigin): ?String {
        authorizations.fetchAdd(1)
        Some(value)
    }
    public func resolve(_: String, _: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        attempts.fetchAdd(1)
        throw IllegalStateException("Unexpected resolution")
    }
    public func connect(_: IPSocketAddress, options!: IOOptions): TcpConnection {
        attempts.fetchAdd(1)
        throw IllegalStateException("Unexpected dial")
    }
}

@Test
func invalidProxyFieldsAreRejectedBeforeResolutionOrDial(): Unit {
    spawnScoped {
        for (value in ["Basic safe\r\nX-Evil: yes", "Basic a\u{000b}b", "Basic a\u{007f}b"]) {
            let route = MutationRoute(value)
            let proxy = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.test", 8080), authorizationProvider: route)
            let raw = HttpCleartextAssembly(route, resolver: Some<Resolver>(route))
            let client = HttpClient(HttpRoute(raw, proxy: Some(proxy)))
            try {
                let _ = @AssertThrows[IllegalArgumentException](client.request("http://origin.test/",
                    Http1ClientRequest(HttpMethod("GET"))))
            } finally { client.close() }
            @Expect(route.authorizations.load(), 1)
            @Expect(route.attempts.load(), 0)
        }
    }.await()
}
