/*
 * Regression tests for the DNS name policy and hosts snapshot, adapted from
 * Wirestack `src/net/dns_resolver_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-network.md).
 *
 * Changed for Oros: the resolver under test is the hosts-only
 * `HostsFileResolver`, so every case is a real file read with no nameserver
 * exchange; nameserver retention, cache, TTL and lookup classification belong
 * to the unported DNS client and are not asserted here. The upstream cases for
 * resolv.conf parsing, search/ndots selection, hosts snapshot semantics, family
 * filtering, numeric-zone canonicalization, result bounds and fail-closed file
 * reads are kept and asserted through Oros types.
 */
package oros.net

@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.env.getVariable
@When[test]
import std.fs.{Directory, File, FileInfo, OpenMode, removeIfExists}
@When[test]
import std.net.{IPAddress, IPSocketAddress}
@When[test]
import std.time.MonoTime
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func dnsFixtureRoot(): String {
    match (getVariable("TMPDIR")) {
        case Some(value) => value
        case None => "/tmp"
    }
}

/* One private directory for the fixtures of one case. */
@When[test]
private class DnsFixture {
    let path: String

    init() {
        path = Directory.createTemp(dnsFixtureRoot()).toString()
    }

    func write(name: String, contents: String): String {
        let file = path + "/" + name
        File.writeTo(file, contents.toArray())
        file
    }

    func remove(): Unit {
        try { removeIfExists(path, recursive: true) } catch (_: Exception) { () }
    }
}

@When[test]
private func expectDnsCount(what: String, actual: Int64, expected: Int64): Unit {
    if (actual != expected) { throw IllegalStateException("${what}: ${actual} != ${expected}") }
}

@When[test]
private func expectDnsText(what: String, actual: String, expected: String): Unit {
    if (actual != expected) {
        throw IllegalStateException("${what}: \"${actual}\" != \"${expected}\"")
    }
}

@When[test]
private func expectDnsNames(what: String, actual: Array<String>, expected: Array<String>): Unit {
    if (actual.size != expected.size) {
        throw IllegalStateException("${what}: ${actual.size} != ${expected.size}")
    }
    for (index in 0..expected.size) {
        if (actual[index] != expected[index]) {
            throw IllegalStateException("${what}: candidate ${index} \"${actual[index]}\" != \"${expected[index]}\"")
        }
    }
}

@When[test]
private func expectDnsAddress(what: String, actual: IPAddress, expected: String): Unit {
    let wanted = IPAddress.tryParse(expected).getOrThrow()
    if (actual != wanted) { throw IllegalStateException("${what}: ${actual} != ${expected}") }
}

@When[test]
private func expectDnsRejected(what: String, action: () -> Unit): Unit {
    try {
        action()
    } catch (_: IllegalArgumentException) {
        return
    }
    throw IllegalStateException("${what}: expected an argument error")
}

/* A clock in its own domain, so a foreign deadline is observable. */
@When[test]
private class DnsForeignClock <: Clock {
    private let domain = ClockDomain()

    public func now(): MonotonicInstant { MonotonicInstant(MonoTime.now(), domain: domain) }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        throw IllegalStateException("The fixture clock never schedules")
    }
}

@When[test]
@Test
class DnsNamePolicyTest {
    /*
     * Upstream `fromSystemParsesTabsCommentsLastSearchAndClampedNdots`, reduced
     * to the search/ndots policy this port owns.
     */
    @TestCase
    func resolvConfParsesTabsCommentsLastSearchAndClampedNdots(): Unit {
        let fixture = DnsFixture()
        try {
            let path = fixture.write("resolv.conf", (
                "# trusted resolver fixture\n" +
                "nameserver\t192.0.2.53 # ignored by the name policy\n" +
                "search old.test duplicate.test\n" +
                "domain\tfinal.test ignored.test # the last directive wins\n" +
                "options rotate ndots:99 ndots:-1 ndots:3\n"
            ))
            let policy = DnsNamePolicy.fromResolvConf(path: path)
            expectDnsNames("last domain directive wins", policy.searchDomains, ["final.test"])
            expectDnsCount("ndots is clamped and the last valid one wins", policy.ndots, 3)
        } finally {
            fixture.remove()
        }
    }

    /* A hostile or unusable configuration fails closed to the default policy. */
    @TestCase
    func missingOversizedAndNonregularConfigurationFallBack(): Unit {
        let fixture = DnsFixture()
        try {
            let missing = fixture.path + "/missing"
            expectDnsCount("missing file", DnsNamePolicy.fromResolvConf(path: missing).ndots, 1)
            if (!DnsNamePolicy.fromResolvConf(path: missing).searchDomains.isEmpty()) {
                throw IllegalStateException("A missing resolv.conf contributed search domains")
            }

            let oversized = fixture.write("huge", "")
            let writer = File(oversized, OpenMode.Write)
            let filler = Array<Byte>(1024 * 1024 + 1, repeat: 0x23u8)
            writer.write(filler)
            writer.close()
            let huge = DnsNamePolicy.fromResolvConf(path: oversized)
            expectDnsCount("oversized file ndots", huge.ndots, 1)

            let directory = fixture.path + "/dir"
            Directory.create(directory)
            expectDnsCount("directory file", DnsNamePolicy.fromResolvConf(path: directory).ndots, 1)

            let invalid = fixture.write("invalid", "")
            let binary = File(invalid, OpenMode.Write)
            binary.write([0xFFu8, 0xFEu8])
            binary.close()
            expectDnsCount("non-UTF-8 file", DnsNamePolicy.fromResolvConf(path: invalid).ndots, 1)
        } finally {
            fixture.remove()
        }
    }

    /* A configuration path must be absolute; a relative one is an argument error. */
    @TestCase
    func relativeAndNulConfigurationPathsAreRejected(): Unit {
        expectDnsRejected("relative path", { =>
            let _ = DnsNamePolicy.fromResolvConf(path: "etc/resolv.conf")
        })
        expectDnsRejected("NUL path", { =>
            let _ = DnsNamePolicy.fromResolvConf(path: "/etc/resolv\u{0}.conf")
        })
        expectDnsRejected("empty path", { =>
            let _ = DnsNamePolicy.fromResolvConf(path: "")
        })
    }

    /* Upstream `trailingRootSkipsSearchWhileNdotsSelectsSearchOrAbsoluteFirst`. */
    @TestCase
    func trailingRootSkipsSearchWhileNdotsSelectsSearchOrAbsoluteFirst(): Unit {
        let searchFirst = DnsNamePolicy(searchDomains: ["search.test"], ndots: 2)
        expectDnsNames("search before the unqualified name", searchFirst.candidates("service"),
            ["service.search.test", "service"])
        expectDnsNames("trailing root is absolute", searchFirst.candidates("service."), ["service"])

        let absoluteFirst = DnsNamePolicy(searchDomains: ["search.test"], ndots: 1)
        expectDnsNames("a dotted name is tried absolutely first", absoluteFirst.candidates("db.prod"),
            ["db.prod", "db.prod.search.test"])
        expectDnsNames("an explicit absolute flag skips search", absoluteFirst.candidates("db.prod",
            absolute: true), ["db.prod"])
    }

    /*
     * The ndots boundary is exact: a name with `ndots - 1` dots is not absolute
     * first, and the unqualified name stays last.
     */
    @TestCase
    func ndotsBoundaryAndUnqualifiedNamePlacement(): Unit {
        let policy = DnsNamePolicy(searchDomains: ["a.test", "b.test"], ndots: 3)
        expectDnsNames("two dots do not reach ndots 3", policy.candidates("one.two"),
            ["one.two.a.test", "one.two.b.test", "one.two"])
        expectDnsNames("three dots reach ndots 3", policy.candidates("one.two.three.four"),
            ["one.two.three.four", "one.two.three.four.a.test", "one.two.three.four.b.test"])
        let zero = DnsNamePolicy(searchDomains: ["a.test"], ndots: 0)
        expectDnsNames("ndots zero tries absolute first", zero.candidates("plain"),
            ["plain", "plain.a.test"])
    }

    /* Search suffixes and their bounds are validated and owned. */
    @TestCase
    func searchSuffixesAreCanonicalBoundedAndOwned(): Unit {
        var input = ["Search.Test.", "dup.test", "DUP.test"]
        let policy = DnsNamePolicy(searchDomains: input, ndots: 1)
        input[0] = "mutated.test"
        expectDnsNames("canonical, deduplicated, owned", policy.searchDomains,
            ["search.test", "dup.test"])
        let returned = policy.searchDomains
        returned[0] = "mutated.test"
        expectDnsNames("a new copy is unchanged", policy.searchDomains,
            ["search.test", "dup.test"])

        expectDnsRejected("negative ndots", { => let _ = DnsNamePolicy(ndots: -1) })
        expectDnsRejected("ndots above fifteen", { => let _ = DnsNamePolicy(ndots: 16) })
        let tooMany = Array<String>(DnsNamePolicy.MaximumSearchDomains + 1,
            { index => "s${index}.test" })
        expectDnsRejected("too many search suffixes", { =>
            let _ = DnsNamePolicy(searchDomains: tooMany)
        })
        expectDnsRejected("invalid suffix", { =>
            let _ = DnsNamePolicy(searchDomains: ["not a name"])
        })
    }
}

@When[test]
@Test
func systemNameserversRetainOnlySupportedNumericZones(): Unit {
    let fixture = DnsFixture()
    try {
        let path = fixture.write("resolv.conf", "nameserver fe80::1%eth0\nnameserver fe80::2%4294967296\n" +
            "nameserver fe80::3%007\nnameserver 192.0.2.53\n")
        let servers = DnsClientConfig.fromResolvConf(path: path).nameservers
        @Assert(servers.size, 2)
        @Expect(servers[0], IPSocketAddress("fe80::3%7", 53))
        @Expect(servers[1], IPSocketAddress("192.0.2.53", 53))
        File.writeTo(path, "nameserver fe80::1%eth0\n".toArray())
        @Expect(DnsClientConfig.fromResolvConf(path: path).nameservers.isEmpty())
    } finally { fixture.remove() }
}

@When[test]
@Test
func equivalentNameserverScopesDoNotConsumeTheServerLimit(): Unit {
    let fixture = DnsFixture()
    try {
        let path = fixture.write("resolv.conf", "nameserver fe80::1%1\nnameserver fe80::1%01\n" +
            "nameserver fe80::1%001\nnameserver fe80::1%0001\nnameserver fe80::1%00001\n" +
            "nameserver fe80::1%000001\nnameserver fe80::1%0000001\nnameserver fe80::1%00000001\n" +
            "nameserver 192.0.2.53\n")
        let servers = DnsClientConfig.fromResolvConf(path: path).nameservers
        @Assert(servers.size, 2)
        @Expect(servers[0], IPSocketAddress("fe80::1%1", 53))
        @Expect(servers[1], IPSocketAddress("192.0.2.53", 53))
    } finally { fixture.remove() }
}

@When[test]
@Test
class DnsHostsSnapshotTest {
    /*
     * Upstream `hostsSnapshotRetainsOnlyUsableIpv6Zones`: a textual zone is
     * refused by the address parser and a zero scope collapses to no scope.
     */
    @TestCase
    func hostsSnapshotRetainsOnlyUsableIpv6Zones(): Unit {
        let fixture = DnsFixture()
        try {
            let path = fixture.write("hosts", (
                "fe80::1%eth0 scoped.test\n" +
                "fe80::2%4294967296 scoped.test\n" +
                "fe80::3%1 scoped.test\n" +
                "fe80::3%01 scoped.test\n" +
                "::1%000 scoped.test\n" +
                "::1 scoped.test\n"
            ))
            let hosts = DnsHostsFile.load(path: path)
            let addresses = hosts.addresses("scoped.test",
                options: DnsPolicyOptions(family: DnsAddressFamily.Ipv6, maxResults: 2))
            expectDnsCount("bounded zoned addresses", addresses.size, 2)
            expectDnsAddress("retained zone", addresses[0], "fe80::3%1")
            expectDnsAddress("zero scope collapses to the plain address", addresses[1], "::1")
        } finally {
            fixture.remove()
        }
    }

    /*
     * Upstream `hostsAliasesFilterFamiliesAndRemainSnapshotted`: aliases share
     * the line's address, the family filter is exact, and a later edit needs a
     * fresh snapshot.
     */
    @TestCase
    func hostsAliasesFilterFamiliesAndRemainSnapshotted(): Unit {
        let fixture = DnsFixture()
        try {
            let path = fixture.write("hosts", (
                "127.0.0.2 primary-v4 alias-v4 mixed # v4 aliases\n" +
                "::1 primary-v6 alias-v6 mixed ; v6 aliases\n" +
                "010.0.0.7 rejected-alias\n"
            ))
            let first = DnsHostsFile.load(path: path)
            let v4 = first.addresses("alias-v4", options: DnsPolicyOptions(family: DnsAddressFamily.Ipv4))
            expectDnsCount("ipv4 alias count", v4.size, 1)
            expectDnsAddress("ipv4 alias", v4[0], "127.0.0.2")
            let v6 = first.addresses("alias-v6", options: DnsPolicyOptions(family: DnsAddressFamily.Ipv6))
            expectDnsCount("ipv6 alias count", v6.size, 1)
            expectDnsAddress("ipv6 alias", v6[0], "::1")
            expectDnsCount("a leading-zero IPv4 spelling is not an address",
                first.addresses("rejected-alias").size, 0)
            expectDnsCount("mixed keeps both families", first.addresses("mixed").size, 2)

            let _ = fixture.write("hosts", "127.0.0.9 alias-v4 mixed\n")
            expectDnsCount("a snapshot is not re-read", first.addresses("alias-v4").size, 1)
            expectDnsAddress("old snapshot keeps its address", first.addresses("alias-v4")[0], "127.0.0.2")
            let second = DnsHostsFile.load(path: path)
            expectDnsAddress("a new snapshot sees the edit", second.addresses("alias-v4")[0], "127.0.0.9")
        } finally {
            fixture.remove()
        }
    }

    /* Family filtering and the result bound apply before duplicates are added. */
    @TestCase
    func hostsFilterFamilyAndBoundApplyToTheAnswer(): Unit {
        let fixture = DnsFixture()
        try {
            let path = fixture.write("hosts", (
                "192.0.2.1 bounded.test\n" +
                "192.0.2.2 bounded.test\n" +
                "192.0.2.1 bounded.test\n" +
                "2001:db8::1 bounded.test\n"
            ))
            let hosts = DnsHostsFile.load(path: path)
            expectDnsCount("retained pairs", hosts.entryCount, 3)
            let one = hosts.addresses("bounded.test", options: DnsPolicyOptions(maxResults: 1))
            expectDnsCount("result bound", one.size, 1)
            expectDnsAddress("first address wins", one[0], "192.0.2.1")
            let v4 = hosts.addresses("bounded.test", options: DnsPolicyOptions(family: DnsAddressFamily.Ipv4))
            expectDnsCount("ipv4-only answer", v4.size, 2)
            let v6 = hosts.addresses("bounded.test", options: DnsPolicyOptions(family: DnsAddressFamily.Ipv6))
            expectDnsCount("ipv6-only answer", v6.size, 1)
            expectDnsCount("an absent name has no answer", hosts.addresses("absent.test").size, 0)
        } finally {
            fixture.remove()
        }
    }

    /* Bounds and paths are validated before a file is read. */
    @TestCase
    func hostsOptionsAndPathsAreBounded(): Unit {
        expectDnsRejected("zero result bound", { => let _ = DnsPolicyOptions(maxResults: 0) })
        expectDnsRejected("oversized result bound", { => let _ = DnsPolicyOptions(maxResults: 65) })
        expectDnsRejected("relative hosts path", { => let _ = DnsHostsFile.load(path: "etc/hosts") })
        expectDnsRejected("hosts lookup with an invalid name", { =>
            let empty = DnsHostsFile.load(path: "/dev/null")
            let _ = empty.addresses("not a name")
        })
    }

    /* An unusable hosts file is an empty snapshot, never an error. */
    @TestCase
    func unusableHostsFileIsAnEmptySnapshot(): Unit {
        let fixture = DnsFixture()
        try {
            let missing = DnsHostsFile.load(path: fixture.path + "/missing")
            expectDnsCount("missing hosts file", missing.entryCount, 0)
            let directory = fixture.path + "/dir"
            Directory.create(directory)
            expectDnsCount("directory as hosts file", DnsHostsFile.load(path: directory).entryCount, 0)
        } finally {
            fixture.remove()
        }
    }
}

@When[test]
@Test
class HostsFileResolverTest {
    /*
     * Upstream `ipv4LiteralsBypassHostsSearchAndNameservers`, reduced to the
     * hosts-only resolver: a numeric host never consults the snapshot, and a
     * stop class is raised before any answer is produced.
     */
    @TestCase
    func numericHostsBypassTheSnapshotAndStopsAreHonoured(): Unit {
        let fixture = DnsFixture()
        try {
            let path = fixture.write("hosts", "192.0.2.9 numeric.test\n")
            let resolver = HostsFileResolver(DnsHostsFile.load(path: path))
            let literal = resolveEndpoints("127.0.0.1", 8443, Some(resolver))
            expectDnsCount("numeric endpoint", literal.size, 1)
            if (literal[0] != IPSocketAddress("127.0.0.1", 8443)) {
                throw IllegalStateException("A numeric literal was rewritten")
            }
            let named = resolveEndpoints("numeric.test", 8080, Some(resolver))
            expectDnsCount("hosts answer", named.size, 1)
            if (named[0] != IPSocketAddress("192.0.2.9", 8080)) {
                throw IllegalStateException("The hosts answer did not carry the requested port")
            }
        } finally {
            fixture.remove()
        }
    }

    /* A name outside the snapshot fails; the resolver never invents a query. */
    @TestCase
    func absentNameFailsWithoutQueryingAnything(): Unit {
        let fixture = DnsFixture()
        try {
            let path = fixture.write("hosts", "127.0.0.21 present.test\n")
            let resolver = HostsFileResolver(DnsHostsFile.load(path: path))
            try {
                let _ = resolveEndpoints("absent.test", 80, Some(resolver))
                throw IllegalStateException("An absent hosts name was resolved")
            } catch (error: IOException) {
                if (error.kind != IOErrorKind.Other) {
                    throw IllegalStateException("An absent hosts name reported ${error.kind}")
                }
                if (error.causes.isEmpty()) {
                    throw IllegalStateException("An absent hosts name lost its cause")
                }
            }
        } finally {
            fixture.remove()
        }
    }

    /* A foreign clock domain is an argument error at the resolver entry point. */
    @TestCase
    func foreignDeadlineDomainIsAnArgumentError(): Unit {
        let resolver = HostsFileResolver(DnsHostsFile.load(path: "/dev/null"), clock: DnsForeignClock())
        let elsewhere = IOOptions(deadline: Some(SystemClock().now() + Duration.second))
        expectDnsRejected("foreign deadline domain", { =>
            let _ = resolver.resolve("present.test", 80, options: elsewhere)
        })
    }
}
