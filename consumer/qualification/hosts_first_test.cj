/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/net/dns_resolver_test.cj. The peer checks every UDP question. */
package oros_dns_loopback

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{DnsClient, DnsClientConfig, DnsError, DnsHostsFile, DnsNamePolicy, DnsResolveReason,
    HostsLookupResult, Resolver}
import oros.testing.ManualClock
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxDnsTransactionIds, LinuxNetworkEngine}
import std.convert.Parsable
import std.env.getVariable
import std.net.IPSocketAddress
import std.unittest.*
import std.unittest.testmacro.*

private func checkLocalStops(route: Resolver): Unit {
    let source = CancellationSource()
    source.cancel()
    for (name in ["precedence.test", "absent.test", "192.0.2.1"]) {
        let stopped = IOOptions(token: source.token)
        let cancelled = @AssertThrows[IOException](route.resolve(name, 80, options: stopped))
        @Expect(cancelled.kind == IOErrorKind.Cancelled && cancelled.transferred == 0)
        let past = IOOptions(deadline: Some(route.clock.now()))
        let expired = @AssertThrows[IOException](route.resolve(name, 80, options: past))
        @Expect(expired.kind == IOErrorKind.TimedOut && expired.transferred == 0)
        let foreignTime = IOOptions(deadline: Some(ManualClock().now()))
        @AssertThrows[IllegalArgumentException](route.resolve(name, 80, options: foreignTime))
    }
    @AssertThrows[IllegalArgumentException](route.resolve("bad..host", 80, options: IOOptions()))
}

private func exerciseHostsFirst(net: LinuxNetworkEngine, hosts: DnsHostsFile, server: IPSocketAddress): Unit {
    let policy = DnsNamePolicy(searchDomains: ["search.test"], ndots: 2)
    let config = DnsClientConfig(nameservers: [server], namePolicy: policy, attempts: 1)
    let client = DnsClient(config: config, udp: { local => net.bindDatagram(local) },
        tcp: net, ids: LinuxDnsTransactionIds(), clock: net.clock)
    try {
        let route: Resolver = hosts.withDns(client)
        let options = IOOptions().withTimeout(8 * Duration.second, net.clock)
        let expected = IPSocketAddress("127.0.0.21", 443)
        let detail: HostsLookupResult = hosts.lookup("Precedence.Test.")
        @Expect(detail.canonicalHost == "precedence.test" && detail.expiresAt.isNone())
        @Expect(detail.candidateCount == 1 && detail.duplicatesRemoved == 1)
        @Expect(detail.addresses, [expected.address])
        checkLocalStops(route)
        @Expect(route.resolve("precedence.test", 443, options: options), [expected])
        @Expect(route.resolve("missing.test", 8443, options: options), [IPSocketAddress("192.0.2.41", 8443)])
        @Expect(route.resolve("missing.test.", 53, options: options), [IPSocketAddress("192.0.2.42", 53)])
        @Expect(!client.isClosed())
        client.close()
        @Expect(route.resolve("PRECEDENCE.TEST.", 443, options: options), [expected])
        @Expect(route.resolve("192.0.2.1", 80, options: options), [IPSocketAddress("192.0.2.1", 80)])
        let failure = @AssertThrows[DnsError](route.resolve("missing.test", 80, options: options))
        @Expect(match (failure.reason) { case Closed => true; case _ => false })
    } finally { client.close() }
}

@Test
func exactHostsHitPrecedesSuffixAndMissPreservesRootDot(): Unit {
    let path = getVariable("OROS_HOSTS_FIXTURE") ?? throw IllegalStateException("Missing hosts path")
    let port = getVariable("OROS_HOSTS_DNS_PORT") ?? throw IllegalStateException("Missing DNS port")
    let server = IPSocketAddress("127.0.0.1", UInt16.parse(port))
    let hosts = DnsHostsFile.load(path: path)
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try { spawnScoped { exerciseHostsFirst(net, hosts, server) }.await() } finally { net.shutdown() }
    } finally { streams.shutdown() }
}
