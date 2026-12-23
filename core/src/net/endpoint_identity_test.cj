/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/common/endpoint_test.cj and src/internal/resolver/resolver_test.cj.
 * Exercise std.net endpoints in Oros plans and explicit hosts snapshots instead
 * of a second address type or a process-wide system resolver. */
package oros.net

import oros.concurrent.CancellationSource
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.testing.ManualClock
import std.env.getTempDirectory
import std.fs.{Directory, File, removeIfExists}
import std.net.{IPSocketAddress, IPv4Address, IPv6Address}
import std.unittest.*
import std.unittest.testmacro.*

@Test
func plannedAddressKeepsItsOctetsAcrossCallerWrites(): Unit {
    let input: Array<Byte> = [192, 0, 2, 1]
    let address = IPv4Address.readBigEndian(input)
    input[0] = 10
    let plan = buildAttemptPlan([IPSocketAddress(address, 443), IPSocketAddress("192.0.2.2", 443)])
    let exposed = plan.candidates
    let ip = (exposed[0].endpoint.address as IPv4Address) ?? throw IllegalStateException("Expected IPv4")
    ip.writeBigEndian(input)
    @Expect(input, [192u8, 0, 2, 1])
    input[0] = 11
    exposed[0] = exposed[1]
    @Expect(plan.candidates[0].endpoint, IPSocketAddress("192.0.2.1", 443))
}

@Test
func attemptIdentityIncludesNumericScopeAndBothPortExtremes(): Unit {
    let bytes = Array<Byte>(16, repeat: 0)
    let plain = IPSocketAddress(IPv6Address.readBigEndian(bytes), 0)
    let scoped = IPSocketAddress(IPv6Address(bytes, scopeId: Some(2u32)), 0)
    let other = IPSocketAddress(IPv6Address(bytes, scopeId: Some(3u32)), 0)
    let high = IPSocketAddress(other.address, 65535u16)
    let candidates = buildAttemptPlan([plain, scoped, other, high, scoped]).candidates
    @Assert(candidates.size, 4)
    @Expect(candidates[0].endpoint, plain)
    @Expect(candidates[0].endpoint.port, 0u16)
    @Expect(candidates[1].endpoint, scoped)
    @Expect(candidates[2].endpoint, other)
    @Expect(candidates[3].endpoint.port, 65535u16)
    @Expect(candidates[3].endpoint.address, other.address)
}

private func withStaticAddresses(run: (DnsHostsFile) -> Unit): Unit {
    let directory = Directory.createTemp(getTempDirectory()).toString()
    try {
        let path = directory + "/hosts"
        File.writeTo(path, ("2001:db8::1 example.test\n192.0.2.1 example.test\n" +
            "192.0.2.2 example.test\n").toArray())
        run(DnsHostsFile.load(path: path))
    } finally { removeIfExists(directory, recursive: true) }
}

@Test
func staticAddressLimitAppliesAfterFamilySelection(): Unit {
    withStaticAddresses { hosts =>
        let options = DnsPolicyOptions(family: DnsAddressFamily.Ipv4, maxResults: 1)
        let result = hosts.addresses("example.test", options: options)
        @Assert(result.size, 1)
        @Expect(result[0], IPSocketAddress("192.0.2.1", 443).address)
        @Expect(!result[0].isIPv6())
    }
}

@Test
func staticResolutionDistinguishesCancellationFromAnExpiredDeadline(): Unit {
    withStaticAddresses { hosts =>
        let clock = ManualClock()
        let resolver = HostsFileResolver(hosts, clock: clock)
        let source = CancellationSource()
        source.cancel()
        let cancelled = IOOptions(token: source.token)
        let expired = IOOptions(deadline: Some(clock.now()))
        let stop = @AssertThrows[IOException](resolver.resolve("example.test", 443, options: cancelled))
        @Expect(stop.kind, IOErrorKind.Cancelled)
        @Expect(stop.transferred, 0)
        let timeout = @AssertThrows[IOException](resolver.resolve("example.test", 443, options: expired))
        @Expect(timeout.kind, IOErrorKind.TimedOut)
        @Expect(timeout.transferred, 0)
        let live = resolver.resolve("example.test", 443, options: IOOptions())
        @Assert(live.size, 3)
        @Expect(live[0], IPSocketAddress("2001:db8::1", 443))
    }
}
