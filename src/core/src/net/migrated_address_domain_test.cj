/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/common/{endpoint,host_name}_test.cj and src/net/dns_resolver_test.cj.
 * A numeric endpoint is validated before it can become a DNS server. */
package oros.net

import std.net.{IPAddress, IPSocketAddress}
import std.unittest.*
import std.unittest.testmacro.*

@Test
func invalidAddressWidthsAndIpv4ZonesNeverBecomeServers(): Unit {
    for (size in [0, 3, 5, 15, 17]) {
        let bytes = Array<Byte>(size, repeat: 0)
        @AssertThrows[IllegalArgumentException](IPSocketAddress(bytes, 53))
    }
    for (zone in ["eth0", "1"]) {
        @Expect(IPAddress.tryParse("192.0.2.1%${zone}").isNone())
        @AssertThrows[IllegalArgumentException](IPSocketAddress("192.0.2.1%${zone}", 53))
    }
    let ipv4 = IPSocketAddress([192u8, 0, 2, 1], 53)
    let ipv6 = IPSocketAddress(Array<Byte>(16, { i => if (i == 15) { 1u8 } else { 0u8 } }), 53)
    let config = DnsClientConfig(nameservers: [ipv4, ipv6])
    @Expect(config.nameservers, [IPSocketAddress("192.0.2.1", 53), IPSocketAddress("::1", 53)])
}

@Test
func scopedServersRequireNumericZoneBeforeAdmission(): Unit {
    for (zone in ["", "eth0", "4294967296", String.fromUtf8(Array<Byte>(65, repeat: b'z'))]) {
        let invalid = "fe80::1%${zone}"
        @Expect(IPAddress.tryParse(invalid).isNone())
        @AssertThrows[IllegalArgumentException](IPSocketAddress(invalid, 53))
    }
    let one = IPSocketAddress("fe80::1%1", 53)
    let last = IPSocketAddress("fe80::1%4294967295", 53)
    let plain = IPSocketAddress("fe80::1", 53)
    let config = DnsClientConfig(nameservers: [one, last, plain])
    let attempts = buildAttemptPlan(config.nameservers).candidates
    @Assert(attempts.size, 3)
    @Expect(attempts[0].endpoint, one)
    @Expect(attempts[1].endpoint, last)
    @Expect(attempts[2].endpoint, plain)
}

@Test
func dnsQuestionsDistinguishRootAndServiceLabelsFromInvalidHostInput(): Unit {
    for (name in ["", "example.com..", ".example", "example..com", "-example.com", "example-.com",
        "例子.test", "example.com:443", "user@example.com", "[2001:db8::1]", "example.com/path",
        "example.com?query", "example.com#fragment"]) {
        let error = @AssertThrows[DnsWireError](dnsEncodeQuery(name, DnsRecordType.A, 1))
        @Expect(match (error.problem) { case DnsWireProblem.InvalidName => true; case _ => false })
    }
    for (name in [".", "exa_mple.com", "_https._tcp.example.com"]) {
        let result = dnsParse(dnsEncodeQuery(name, DnsRecordType.A, 1))
        @Assert(result.questions.size, 1)
        @Expect(result.questions[0].name, name)
    }
}
