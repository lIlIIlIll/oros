/*
 * Provider-neutral certificate identity matching.
 *
 * Adapted from Wirestack `src/hostname_verifier.cj` and the SAN container of
 * `src/trust.cj` at commit d496a242fec98cc3271f8f71b5a79a3aba60feea
 * (Apache-2.0; see THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.tls`; the Wirestack `IpAddress` and
 * `HostName` value types are not copied — IP values are the standard
 * `std.net.IPAddress` and DNS names are canonical ASCII `String`s validated at
 * this boundary; the native `subjectAltName` extractor that the upstream file
 * declared is deliberately absent, so importing this package links no TLS
 * provider. A Common Name is still not representable and is never consulted:
 * matching is SAN-only. The 256-identity bound, whole-leftmost-label wildcard
 * rule, A-label profile, case folding and DNS/IP separation are the upstream
 * ones. The upstream zoned-IPv6 refusal is enforced earlier here instead: the
 * standard IP value cannot represent a zone, so `IPAddress.tryParse` and
 * `IPSocketAddress` already reject a scoped literal before this layer runs.
 *
 * Nothing here performs I/O, chooses a provider or reports a verified chain:
 * this value only answers "does this SAN set match this reference name".
 */

package oros.tls

import oros.text.{asciiLower, isAsciiAlphanumeric}
import std.deriving.Derive
import std.net.IPAddress

/* The maximum number of certificate identities one SAN set may carry. */
public const TlsMaximumSubjectAltNames: Int64 = 256

/* Why an identity value or a match was refused. */
@Derive[Equatable, ToString]
public enum TlsIdentityErrorCode {
    /* No DNS subjectAltName matches the reference DNS name. */
    | NoMatchingDnsSan
    /* No IP subjectAltName matches the reference IP address. */
    | NoMatchingIpSan
    /* A DNS subjectAltName is not an ASCII A-label or a whole left wildcard. */
    | InvalidDnsSan
    /* The SAN set exceeds `TlsMaximumSubjectAltNames`. */
    | TooManySubjectAlternativeNames
    /* The reference DNS name is not a canonical ASCII host name. */
    | InvalidReferenceDnsName
}

/* A refused identity value or match; `code` is stable across releases. */
public class TlsIdentityException <: Exception {
    public let code: TlsIdentityErrorCode

    public init(code: TlsIdentityErrorCode, message: String) {
        super(message)
        this.code = code
    }

    protected override func getClassName(): String { "TlsIdentityException" }
}

/*
 * What a certificate must contain for a connection to be accepted. The DNS
 * form is canonical ASCII, so two spellings of one name compare equal.
 */
public enum TlsReferenceIdentity {
    | Dns(String)
    | Ip(IPAddress)

    /* Validates and canonicalises a reference DNS name; never resolves it. */
    public static func dns(name: String): TlsReferenceIdentity {
        TlsReferenceIdentity.Dns(canonicalDnsName(name, invalidReference))
    }

    /* An unambiguous IP reference; no resolution and no zone. */
    public static func ip(address: IPAddress): TlsReferenceIdentity {
        TlsReferenceIdentity.Ip(address)
    }

    /* Validates even a directly constructed enum case before use as a peer identity. */
    public prop text: String {
        get() {
            match (this) {
                case TlsReferenceIdentity.Dns(name) => canonicalDnsName(name, invalidReference)
                case TlsReferenceIdentity.Ip(address) => "ip:${address}"
            }
        }
    }
}

/* The concrete SAN entry that accepted the reference. */
public struct TlsIdentityEvidence {
    /* The canonicalised reference name, as compared. */
    public let referenceIdentity: String
    /* The SAN spelling that matched, already canonicalised. */
    public let matchedSubjectAlternativeName: String
    /* True only when the matched DNS SAN was a whole-leftmost-label wildcard. */
    public let wildcard: Bool

    public init(referenceIdentity: String, matchedSubjectAlternativeName: String, wildcard: Bool) {
        this.referenceIdentity = referenceIdentity
        this.matchedSubjectAlternativeName = matchedSubjectAlternativeName
        this.wildcard = wildcard
    }
}

/*
 * The SAN-only identity set of one certificate. Construction canonicalises and
 * validates everything, so a malformed entry fails here and never at match
 * time. Instances are immutable: both accessors return copies.
 */
public class TlsSubjectAltNames {
    private let dnsNames: Array<String>
    private let ipAddresses: Array<IPAddress>

    public init(dnsNames: Array<String>, ipAddresses: Array<IPAddress>) {
        if (dnsNames.size + ipAddresses.size > TlsMaximumSubjectAltNames) {
            throw TlsIdentityException(
                TlsIdentityErrorCode.TooManySubjectAlternativeNames,
                "certificate exceeds the subjectAltName identity limit")
        }
        let canonical = Array<String>(dnsNames.size, {index => canonicalDnsSan(dnsNames[index])})
        this.dnsNames = canonical
        this.ipAddresses = ipAddresses.clone()
    }

    public func dnsSubjectAlternativeNames(): Array<String> { dnsNames.clone() }

    public func ipSubjectAlternativeNames(): Array<IPAddress> { ipAddresses.clone() }

    /*
     * Matches one reference against this set. DNS references never consult IP
     * entries and IP references never consult DNS entries; a common name is not
     * part of this value at all.
     */
    public func verify(reference: TlsReferenceIdentity): TlsIdentityEvidence {
        match (reference) {
            /* A reference is canonicalised here as well, because the enum case
             * is constructible; matching never depends on the caller's spelling. */
            case TlsReferenceIdentity.Dns(name) =>
                verifyDns(canonicalDnsName(name, invalidReference))
            case TlsReferenceIdentity.Ip(address) => verifyIp(address)
        }
    }

    private func verifyDns(reference: String): TlsIdentityEvidence {
        for (pattern in dnsNames) {
            if (dnsPatternMatches(pattern, reference)) {
                return TlsIdentityEvidence(reference, pattern, pattern.startsWith("*."))
            }
        }
        throw TlsIdentityException(
            TlsIdentityErrorCode.NoMatchingDnsSan,
            "reference DNS identity does not match any DNS subjectAltName")
    }

    private func verifyIp(reference: IPAddress): TlsIdentityEvidence {
        for (candidate in ipAddresses) {
            if (candidate == reference) {
                return TlsIdentityEvidence("ip:${reference}", "ip:${candidate}", false)
            }
        }
        throw TlsIdentityException(
            TlsIdentityErrorCode.NoMatchingIpSan,
            "reference IP identity does not match any IP subjectAltName")
    }
}

/* A certificate DNS SAN is either an A-label set or one whole left wildcard. */
private func canonicalDnsSan(value: String): String {
    let canonical = asciiLower(value)
    if (canonical.startsWith("*.")) {
        let suffix = canonical[2..]
        let validated = try {
            canonicalDnsName(suffix, invalidSan)
        } catch (_: TlsIdentityException) {
            throw invalidSan()
        }
        if (validated.split(".").size < 2) {
            throw invalidSan()
        }
        return "*.${validated}"
    }
    if (canonical.contains("*")) { throw invalidSan() }
    try {
        canonicalDnsName(canonical, invalidSan)
    } catch (_: TlsIdentityException) {
        throw invalidSan()
    }
}

/*
 * Canonical ASCII host-name validation: 1..253 bytes, labels of 1..63 bytes
 * starting and ending with an ASCII letter or digit. A trailing root dot is
 * removed. Nothing is resolved and no IDNA conversion is attempted; an A-label
 * is accepted only when the caller wrote it.
 */
private func canonicalDnsName(value: String, failure: () -> TlsIdentityException): String {
    if (value.isEmpty()) { throw failure() }
    let withoutRoot = if (value.size > 1 && value.endsWith(".")) {
        value[..value.size - 1]
    } else {
        value
    }
    if (withoutRoot.isEmpty() || withoutRoot.size > 253 || withoutRoot.endsWith(".")) { throw failure() }
    let canonical = asciiLower(withoutRoot)
    for (label in canonical.split(".")) {
        if (!isDnsLabel(label)) { throw failure() }
    }
    canonical
}

private func isDnsLabel(label: String): Bool {
    if (label.isEmpty() || label.size > 63) { return false }
    if (!isAsciiAlphanumeric(label[0]) || !isAsciiAlphanumeric(label[label.size - 1])) { return false }
    for (i in 0..label.size) {
        if (label[i] != b'-' && !isAsciiAlphanumeric(label[i])) { return false }
    }
    true
}

/*
 * A wildcard covers exactly one additional left-most label: "*.example.org"
 * matches "api.example.org" and not "example.org" or "a.b.example.org".
 */
private func dnsPatternMatches(pattern: String, reference: String): Bool {
    if (!pattern.startsWith("*.")) { return pattern == reference }
    let suffix = pattern[2..]
    if (reference.split(".").size != suffix.split(".").size + 1) { return false }
    reference.endsWith(".${suffix}")
}

private func invalidSan(): TlsIdentityException {
    TlsIdentityException(
        TlsIdentityErrorCode.InvalidDnsSan,
        "DNS subjectAltName must be an ASCII A-label or a whole left-most wildcard")
}

private func invalidReference(): TlsIdentityException {
    TlsIdentityException(
        TlsIdentityErrorCode.InvalidReferenceDnsName,
        "reference DNS identity must be a canonical ASCII host name")
}
