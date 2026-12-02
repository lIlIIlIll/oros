package oros.net

@When[test]
import oros.io.IOOptions
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.unittest.testmacro.*

@When[test]
private class FixtureResolver <: Resolver {
    public prop clock: Clock { get() { SystemClock() } }
    var lookups: Int64 = 0

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        if (host != "service.example.test") { throw IllegalStateException("Unexpected DNS lookup") }
        lookups++
        [IPSocketAddress("192.0.2.25", port)]
    }
}

@When[test]
@Test
func numericEndpointsNeverInvokeTheSelectedResolver(): Unit {
    let resolver = FixtureResolver()
    let ipv4 = resolveEndpoints("192.0.2.9", 8443, Some(resolver))
    let ipv6 = resolveEndpoints("2001:db8::19", 4321, None)
    if (ipv4.size != 1 || ipv4[0] != IPSocketAddress("192.0.2.9", 8443) ||
        ipv6.size != 1 || ipv6[0] != IPSocketAddress("2001:db8::19", 4321) || resolver.lookups != 0) {
        throw IllegalStateException("A numeric endpoint was rewritten or looked up")
    }
    let named = resolveEndpoints("service.example.test", 8080, Some(resolver))
    if (resolver.lookups != 1 || named.size != 1 || named[0] != IPSocketAddress("192.0.2.25", 8080)) {
        throw IllegalStateException("The hostname did not use its explicit resolver")
    }
    var refused = false
    try { resolveEndpoints("service.example.test", 8080, None) }
    catch (_: IllegalStateException) { refused = true }
    if (!refused) { throw IllegalStateException("A hostname acquired an implicit resolver") }
}
