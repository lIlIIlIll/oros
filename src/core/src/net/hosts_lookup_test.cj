/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/resolver/resolver_test.cj. Static origin is expressed by the
 * result type. No system resolver or DNS client participates. */
package oros.net

import oros.io.{IOErrorKind, IOException, IOOptions}
import std.env.getTempDirectory
import std.fs.{Directory, File, removeIfExists}
import std.net.IPSocketAddress
import std.unittest.*
import std.unittest.testmacro.*

private func capturedHosts(text: String): DnsHostsFile {
    let folder = Directory.createTemp(getTempDirectory()).toString()
    try {
        let path = folder + "/hosts"
        File.writeTo(path, text.toArray())
        let snapshot = DnsHostsFile.load(path: path)
        File.writeTo(path, "192.0.2.9 example.test\n".toArray())
        snapshot
    } finally { removeIfExists(folder, recursive: true) }
}

@Test
func staticResultOwnsCanonicalCandidatesWithoutExpiry(): Unit {
    let hosts = capturedHosts("::1 example.test\n127.0.0.1 example.test\n::1%000 EXAMPLE.TEST.\n")
    let answer: HostsLookupResult = hosts.lookup("ExAmPlE.TeSt.")
    let v6 = IPSocketAddress("::1", 0).address
    let v4 = IPSocketAddress("127.0.0.1", 0).address
    @Expect(answer.canonicalHost, "example.test")
    @Expect(answer.candidateCount, 2)
    @Expect(answer.duplicatesRemoved, 1)
    @Expect(answer.expiresAt.isNone())
    let copy = answer.addresses
    @Expect(copy, [v6, v4])
    copy[0] = v4
    @Expect(answer.addresses, [v6, v4])
    @Expect(hosts.addresses("example.test"), [v6, v4])
}

@Test
func staticCountsFollowAliasesFamilyScopeAndReturnedPrefix(): Unit {
    let hosts = capturedHosts("fe80::1%1 a.test b.test\nfe80::1%01 a.test\nfe80::1%2 a.test\n" +
        "192.0.2.1 a.test a.test A.TEST.\n192.0.2.2 a.test a.test\n")
    @Expect(hosts.lookup("b.test").duplicatesRemoved, 0)
    let v6 = hosts.lookup("a.test", options: DnsPolicyOptions(family: DnsAddressFamily.Ipv6))
    @Expect(v6.addresses, [IPSocketAddress("fe80::1%1", 0).address, IPSocketAddress("fe80::1%2", 0).address])
    @Expect(v6.duplicatesRemoved, 1)
    let v4 = hosts.lookup("a.test", options: DnsPolicyOptions(family: DnsAddressFamily.Ipv4, maxResults: 1))
    @Expect(v4.addresses, [IPSocketAddress("192.0.2.1", 0).address])
    @Expect(v4.duplicatesRemoved, 2)
    @Expect(hosts.lookup("a.test").duplicatesRemoved, 4)
}

@Test
func staticCaptureEndsAtTheLastUniqueSlot(): Unit {
    let lines = Array<String>(4096, { i => "192.0.2.1 n${i}.test" })
    let hosts = capturedHosts(String.join(lines, delimiter: "\n") + " n0.test extra.test\n")
    @Expect(hosts.entryCount, 4096)
    @Expect(hosts.lookup("n4095.test").candidateCount, 1)
    @Expect(hosts.lookup("n0.test").duplicatesRemoved, 0)
    @Expect(hosts.addresses("extra.test").isEmpty())
}

@Test
func missingStaticNameIsNotAnEmptyFamily(): Unit {
    let hosts = capturedHosts("192.0.2.1 only.test\n")
    let options = DnsPolicyOptions(family: DnsAddressFamily.Ipv6)
    let missing = @AssertThrows[DnsError](hosts.lookup("missing.test", options: options))
    let empty = @AssertThrows[DnsError](hosts.lookup("only.test", options: options))
    @Expect(match (missing.reason) { case NameNotFound => true; case _ => false })
    @Expect(match (empty.reason) { case NoData => true; case _ => false })
    for (failure in [missing, empty]) {
        @Expect(failure.kind == IOErrorKind.Other && failure.transferred == 0 && failure.nativeStatus == 0)
        @Expect(!failure.servedFromCache && failure.nameserver.isNone())
    }
    @Expect(hosts.addresses("only.test", options: options).isEmpty())
    let old = @AssertThrows[IOException](HostsFileResolver(hosts).resolve("missing.test", 80, options: IOOptions()))
    @Expect(old.kind == IOErrorKind.Other && old.causes.size == 1 && old.causes[0] is IllegalStateException)
    @AssertThrows[IllegalArgumentException](hosts.lookup("bad..name"))
    for (limit in [0, 65, 1025]) { @AssertThrows[IllegalArgumentException](DnsPolicyOptions(maxResults: limit)) }
}
