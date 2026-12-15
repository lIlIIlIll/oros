/*
 * Regression tests for provider-neutral certificate identity matching, adapted
 * from Wirestack `src/internal/trust/hostname_test.cj`,
 * `src/internal/trust/trust_test.cj` (SAN and trust-identity cases) and
 * `src/internal/trust/m3_028_hostname_fuzz_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.tls`; fixtures are `std.net.IPAddress`
 * values instead of the Wirestack `IpAddress` struct; assertions use explicit
 * failure messages instead of `@Expect`; the DER-level SAN extraction and chain
 * cases moved with the provider and are not asserted here. Every upstream
 * matching rule — exact case-insensitive A-label equality, whole-leftmost-label
 * wildcard, invalid wildcard rejection, DNS/IP separation and the 256/257 SAN
 * bound — is preserved verbatim, and the reference-name validation is asserted
 * separately because this file also carries it.
 *
 * Nothing here links a TLS provider: this is the pure identity slice.
 */

package oros.tls

@When[test]
import std.net.IPAddress
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* ---- fixtures ---- */

@When[test]
private func san(dnsNames: Array<String>, ipAddresses!: Array<IPAddress> = Array<IPAddress>()):
    TlsSubjectAltNames {
    TlsSubjectAltNames(dnsNames, ipAddresses)
}

@When[test]
private func ip(text: String): IPAddress { IPAddress.tryParse(text).getOrThrow() }

@When[test]
private func expectDnsMatch(names: TlsSubjectAltNames, reference: String, matched: String,
    wildcard: Bool): Unit {
    let evidence = names.verify(TlsReferenceIdentity.dns(reference))
    if (evidence.matchedSubjectAlternativeName != matched) {
        throw IllegalStateException(
            "matched ${evidence.matchedSubjectAlternativeName} != ${matched}")
    }
    if (evidence.wildcard != wildcard) {
        throw IllegalStateException("wildcard ${evidence.wildcard} != ${wildcard}")
    }
}

@When[test]
private func expectDnsMismatch(names: TlsSubjectAltNames, reference: String): Unit {
    try {
        let _ = names.verify(TlsReferenceIdentity.dns(reference))
    } catch (error: TlsIdentityException) {
        if (error.code == TlsIdentityErrorCode.NoMatchingDnsSan) { return }
        throw IllegalStateException("unexpected identity code ${error.code}")
    }
    throw IllegalStateException("${reference} matched but should not")
}

@When[test]
private func expectIdentityCode(code: TlsIdentityErrorCode, action: () -> Unit): Unit {
    try {
        action()
    } catch (error: TlsIdentityException) {
        if (error.code == code) { return }
        throw IllegalStateException("identity code ${error.code} != ${code}")
    }
    throw IllegalStateException("no identity failure, expected ${code}")
}

/* ---- upstream cases ---- */

// Reproduce the 2,048 default hostname mutations with an explicit verdict
// for every input, not just equality of two calls to the same implementation.
@When[test]
@Test
func hostnameMutationsHaveDeterministicTypedTerminals(): Unit {
    for (index in 0..2048) {
        match (index % 12) {
            case 0 => expectDnsMatch(san(["example.com"]), "example.com", "example.com", false)
            case 1 => expectDnsMatch(san(["*.example.org"]), "node${index}.example.org", "*.example.org", true)
            case 2 => expectIdentityCode(TlsIdentityErrorCode.InvalidDnsSan, { => let _ = san(["foo*.example.org"]) })
            case 3 => expectIdentityCode(TlsIdentityErrorCode.InvalidDnsSan, { => let _ = san(["*.*.example.org"]) })
            case 4 => expectIdentityCode(TlsIdentityErrorCode.InvalidDnsSan, { => let _ = san(["*.com"]) })
            case 5 => expectDnsMatch(san(["xn--bcher-kva.example"]), "XN--BCHER-KVA.EXAMPLE",
                "xn--bcher-kva.example", false)
            case 6 =>
                let host = "host${index}.example"
                expectDnsMatch(san([host]), host, host, false)
            case 7 => expectIdentityCode(TlsIdentityErrorCode.InvalidDnsSan, { => let _ = san(["host_${index}.example"]) })
            case 8 => expectIdentityCode(TlsIdentityErrorCode.InvalidDnsSan, { => let _ = san([".example.com"]) })
            case 9 => expectDnsMatch(san(["example.com."]), "example.com.", "example.com", false)
            case 10 => expectIdentityCode(TlsIdentityErrorCode.InvalidDnsSan, { => let _ = san(["a..example.com"]) })
            case _ => expectDnsMismatch(san(["a${index}.example.com"]), "b${index}.example.com")
        }
    }
}

@When[test]
@Test
func exactDnsAndAsciiIdnaALabelMatchCaseInsensitively(): Unit {
    let names = san(["EXAMPLE.COM", "xn--bcher-kva.example"])
    expectDnsMatch(names, "example.com", "example.com", false)
    expectDnsMatch(names, "XN--BCHER-KVA.EXAMPLE", "xn--bcher-kva.example", false)
    let evidence = names.verify(TlsReferenceIdentity.dns("XN--BCHER-KVA.EXAMPLE"))
    if (evidence.referenceIdentity != "xn--bcher-kva.example") {
        throw IllegalStateException("reference ${evidence.referenceIdentity} is not canonical")
    }
}

@When[test]
@Test
func wildcardMatchesExactlyOneLeftmostLabelOnly(): Unit {
    let names = san(["*.example.org"])
    expectDnsMatch(names, "api.example.org", "*.example.org", true)
    expectDnsMismatch(names, "example.org")
    expectDnsMismatch(names, "deep.api.example.org")
    expectDnsMismatch(names, "apiexample.org")
}

@When[test]
@Test
func invalidOrOverbroadWildcardsAreRejectedAtCertificateBoundary(): Unit {
    for (value in ["foo*.example.org", "*.*.example.org", "*.com", "\u{4f8b}\u{5b50}.example"]) {
        expectIdentityCode(TlsIdentityErrorCode.InvalidDnsSan, { => san([value]) })
    }
}

@When[test]
@Test
func dnsAndIpReferenceIdentitiesNeverCrossMatch(): Unit {
    let loopback = ip("127.0.0.1")
    let dnsOnly = san(["127.0.0.1"])
    expectIdentityCode(TlsIdentityErrorCode.NoMatchingIpSan, { =>
        let _ = dnsOnly.verify(TlsReferenceIdentity.ip(loopback))
    })
    let ipOnly = san(Array<String>(), ipAddresses: [loopback])
    expectDnsMismatch(ipOnly, "127.0.0.1")
    let evidence = ipOnly.verify(TlsReferenceIdentity.ip(loopback))
    if (!evidence.matchedSubjectAlternativeName.startsWith("ip:")) {
        throw IllegalStateException("IP evidence is not tagged")
    }
}

@When[test]
@Test
func subjectAlternativeNameCountIsHardBounded(): Unit {
    /* Exactly the bound is accepted; one more is refused. */
    let allowed = Array<String>(TlsMaximumSubjectAltNames, {index => "host${index}.example"})
    let _ = san(allowed)
    let refused = Array<String>(TlsMaximumSubjectAltNames + 1, {index => "host${index}.example"})
    expectIdentityCode(TlsIdentityErrorCode.TooManySubjectAlternativeNames, { => san(refused) })
    /* DNS and IP entries share the same budget. */
    expectIdentityCode(TlsIdentityErrorCode.TooManySubjectAlternativeNames, { =>
        san(Array<String>(TlsMaximumSubjectAltNames, {index => "host${index}.example"}),
            ipAddresses: [ip("192.0.2.1")])
    })
}

/* ---- Oros-specific obligations for this slice ---- */

@When[test]
@Test
func ipEvidenceIsExactAndFamilySeparated(): Unit {
    let v4 = ip("192.0.2.7")
    let names = san(["example.test"], ipAddresses: [ip("192.0.2.8"), v4])
    let evidence = names.verify(TlsReferenceIdentity.ip(v4))
    if (evidence.wildcard) { throw IllegalStateException("IP evidence cannot be a wildcard") }
    /* An IPv6 reference never matches a stored IPv4 value with equal bytes. */
    expectIdentityCode(TlsIdentityErrorCode.NoMatchingIpSan, { =>
        let _ = san(Array<String>(), ipAddresses: [v4]).verify(TlsReferenceIdentity.ip(ip("::c000:207")))
    })
}

@When[test]
@Test
func commonNameIsNotRepresentableSoItCannotFallBack(): Unit {
    /*
     * The SAN container has no CN input at all. A certificate whose only
     * identity is a common name therefore presents an empty set, and a name
     * that matches that CN still fails — there is no fallback path to enable.
     */
    let empty = san(Array<String>())
    expectDnsMismatch(empty, "only-a-common-name.example")
    expectIdentityCode(TlsIdentityErrorCode.NoMatchingIpSan, { =>
        let _ = empty.verify(TlsReferenceIdentity.ip(ip("2001:db8::1")))
    })
}

@When[test]
@Test
func referenceDnsNamesAreValidatedAndCanonicalised(): Unit {
    let names = san(["example.test"])
    expectIdentityCode(TlsIdentityErrorCode.InvalidReferenceDnsName, { =>
        let _ = names.verify(TlsReferenceIdentity.dns(""))
    })
    expectIdentityCode(TlsIdentityErrorCode.InvalidReferenceDnsName, { =>
        let _ = names.verify(TlsReferenceIdentity.dns("bad..example.test"))
    })
    expectIdentityCode(TlsIdentityErrorCode.InvalidReferenceDnsName, { =>
        let _ = names.verify(TlsReferenceIdentity.dns("under_score.example.test"))
    })
    /* The root dot is not part of the name, and case does not matter. */
    expectDnsMatch(names, "EXAMPLE.TEST.", "example.test", false)
}

@When[test]
@Test
func sanCopiesCannotMutateStoredIdentity(): Unit {
    let names = san(["example.test"], ipAddresses: [ip("192.0.2.9")])
    let dns = names.dnsSubjectAlternativeNames()
    dns[0] = "attacker.test"
    let addresses = names.ipSubjectAlternativeNames()
    addresses[0] = ip("198.51.100.1")
    expectDnsMatch(names, "example.test", "example.test", false)
    let evidence = names.verify(TlsReferenceIdentity.ip(ip("192.0.2.9")))
    if (!evidence.referenceIdentity.startsWith("ip:")) {
        throw IllegalStateException("stored IP identity was mutated")
    }
}
