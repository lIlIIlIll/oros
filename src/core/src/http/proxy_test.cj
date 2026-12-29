/*
 * Proxy policy regression tests.
 *
 * Adapted from Wirestack `src/http/proxy_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros: origins are `HttpOrigin`, endpoints use `std.net.IPAddress`
 * literals, and the resolver member of `HttpProxyConfig` is gone, so the
 * upstream `StaticResolver` fixture is not needed. Every assertion of the
 * upstream cases is retained, plus one case for endpoint literal rejection
 * and credential-hook error/value validation.
 */

package oros.http

@When[test]
import std.net.IPAddress
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class HttpProxyPolicyTest {
    @TestCase
    func noProxyMatchesDnsBoundariesAndOptionalPorts(): Unit {
        let policy = NoProxyPolicy(["example.com", ".internal.test", "api.test:8443"])
        @Expect(policy.matches(HttpOrigin.parse("https://example.com/")))
        @Expect(policy.matches(HttpOrigin.parse("https://www.example.com/")))
        @Expect(!policy.matches(HttpOrigin.parse("https://notexample.com/")))
        @Expect(policy.matches(HttpOrigin.parse("http://deep.internal.test/")))
        @Expect(policy.matches(HttpOrigin.parse("https://api.test:8443/")))
        @Expect(!policy.matches(HttpOrigin.parse("https://api.test/")))
    }

    @TestCase
    func noProxyMatchesTypedIpLiteralsExactlyAndWildcardExplicitly(): Unit {
        let policy = NoProxyPolicy(["127.0.0.1", "[2001:db8::1]:443"])
        @Expect(policy.matches(HttpOrigin.parse("http://127.0.0.1/")))
        @Expect(!policy.matches(HttpOrigin.parse("http://127.0.0.2/")))
        @Expect(policy.matches(HttpOrigin.parse("https://[2001:db8::1]/")))
        @Expect(!policy.matches(HttpOrigin.parse("http://[2001:db8::1]/")))
        @Expect(NoProxyPolicy(["*"]).matches(HttpOrigin.parse("https://anything.test/")))
    }

    @TestCase
    func endpointsRetainDnsIpv4AndIpv6RouteIdentity(): Unit {
        let dns = HttpProxyEndpoint.hostname("Proxy.Example", 8080)
        @Expect(dns.identity, "proxy.example:8080")
        @Expect(dns.hostName.isSome())
        let ipv4 = HttpProxyEndpoint.address(IPAddress.parse("192.0.2.1"), 3128)
        @Expect(ipv4.identity, "192.0.2.1:3128")
        let ipv6 = HttpProxyEndpoint.address(IPAddress.parse("::"), 3128)
        @Expect(ipv6.identity.startsWith("["))
        @Expect(ipv6.identity.endsWith("]:3128"))
    }

    @TestCase
    func routeSelectionUsesNoProxyWithoutCallingAuthorizationHook(): Unit {
        let config = HttpProxyConfig(
            HttpProxyEndpoint.hostname("proxy.test", 8080),
            noProxy: NoProxyPolicy(["direct.test"])
        )
        match (config.routeFor(HttpOrigin.parse("http://direct.test/"))) {
            case HttpProxyRoute.Direct => @Expect(true)
            case _ => @Expect(false)
        }
        match (config.routeFor(HttpOrigin.parse("http://origin.test/"))) {
            case HttpProxyRoute.Proxy(selected) => @Expect(selected.endpoint.identity, "proxy.test:8080")
            case _ => @Expect(false)
        }
        @Expect(config.authorization(HttpOrigin.parse("http://origin.test/")).isNone())
    }

    @TestCase
    func rejectsAmbiguousNoProxyPatternsAndEndpointPorts(): Unit {
        for (pattern in ["", "*example.com", "example.com/path", "user@example.com"]) {
            var rejected = false
            try {
                let _ = NoProxyPolicy([pattern])
            } catch (_: IllegalArgumentException) {
                rejected = true
            }
            @Expect(rejected)
        }
        var portRejected = false
        try {
            let _ = HttpProxyEndpoint.hostname("proxy.test", 0)
        } catch (_: IllegalArgumentException) {
            portRejected = true
        }
        @Expect(portRejected)
    }

    /*
     * Oros addition: an endpoint name is never an address literal, and a
     * credential hook failure or unsafe value aborts authorization rather than
     * falling back to anonymous access.
     */
    @TestCase
    func credentialHookFailureAndLiteralEndpointNamesStayIsolated(): Unit {
        for (literal in ["127.0.0.1", "[::1]"]) {
            var rejected = false
            try {
                let _ = HttpProxyEndpoint.hostname(literal, 8080)
            } catch (_: IllegalArgumentException) {
                rejected = true
            }
            @Expect(rejected)
        }
        let provider = FailingProxyAuthorization()
        let failing = HttpProxyConfig(
            HttpProxyEndpoint.hostname("proxy.test", 8080),
            authorizationProvider: provider
        )
        let refused = @AssertThrows[IllegalStateException](failing.authorization(HttpOrigin.parse("http://origin.test/")))
        @Expect(refEq(refused, provider.failure))

        for (value in ["Basic abc\r\nX-Evil: yes", "Basic ", "Bearer\tfoo", "Digest", " Basic abc", "Basic/1 abc"]) {
            let injected = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.test", 8080),
                authorizationProvider: FixedProxyAuthorization(value))
            let _ = @AssertThrows[IllegalArgumentException](injected.authorization(HttpOrigin.parse("http://origin.test/")))
        }

        let accepted = HttpProxyConfig(
            HttpProxyEndpoint.hostname("proxy.test", 8080),
            authorizationProvider: FixedProxyAuthorization("Basic dXNlcjpwYXNz")
        )
        @Expect(accepted.authorization(HttpOrigin.parse("http://origin.test/")),
            Some("Basic dXNlcjpwYXNz"))
    }
}

@When[test]
private class FailingProxyAuthorization <: HttpProxyAuthorizationProvider {
    let failure = IllegalStateException("credential backend unavailable")
    public func authorization(proxy: HttpProxyEndpoint, target: HttpOrigin): ?String {
        throw failure
    }
}

@When[test]
private class FixedProxyAuthorization <: HttpProxyAuthorizationProvider {
    private let value: String

    init(value: String) { this.value = value }

    public func authorization(proxy: HttpProxyEndpoint, target: HttpOrigin): ?String { Some(value) }
}
