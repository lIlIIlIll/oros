/*
 * Provider-neutral TLS session configuration and the sealed execution SPI.
 *
 * Adapted from Wirestack `src/internal/tls_engine/{package,context}.cj` and the
 * configuration value types of `src/tls_contract.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.tls`; the Wirestack root-package type
 * aliases are gone, so every name here is declared once in this package. The
 * provider handle, `TlsProviderFactory` and native selection live in the
 * separate `oros_awslc` CJPM module and are reached only through the
 * sealed `TlsProvider` interface, which carries no handle, no native
 * archive and no default instance. Security policy, capability gating, ALPN
 * validation, version-range validation and trust resolution are the upstream
 * rules; naming a context never creates a provider, resolves DNS or touches a
 * file system.
 *
 * Nothing here performs I/O. A context is a validated immutable description;
 * `TlsConnection` in this package does the pumping, and an application supplies
 * the provider instance explicitly.
 */

package oros.tls

import std.deriving.Derive
import std.sync.{AtomicUInt64, Monitor}

/* What a provider says it can do. Never inferred from a provider name. */
@Derive[Equatable, ToString]
public enum TlsCapability {
    | SystemTrust
    | CustomRoots
    | HardwareKeys
    | ClientCertificate
    | ServerMode
    | Tls12
    | Tls13
    | Http2
    | ExternalSigner
    | NetworkBinding
    | ExternalDecryptor
    /* Explicit test-build key logging; never available in a release provider. */
    | KeyLog
}

/* Which protocol versions a context may negotiate. */
@Derive[Equatable, ToString]
public enum TlsVersion {
    | Tls12
    | Tls13
}

/* Frozen policy presets. No raw cipher string is accepted anywhere. */
@Derive[Equatable, ToString]
public enum TlsSecurityProfile {
    | Compatible
    | Modern
    | StrictTls13
}

/* What a server requires from a client certificate. */
@Derive[Equatable, ToString]
public enum ClientAuthentication {
    | None
    | Optional
    | Required
}

/* Why a context could not be built. */
@Derive[Equatable, ToString]
public enum TlsContextErrorCode {
    | MissingTrust
    | MissingIdentity
    | InvalidVersionRange
    | InvalidAlpn
    | UnsupportedCapability
    | InvalidHook
}

/* A refused context; `code` and `capability` identify the rule. */
public class TlsContextException <: Exception {
    public let code: TlsContextErrorCode
    public let capability: ?TlsCapability

    public init(code: TlsContextErrorCode, message: String, capability!: ?TlsCapability = None) {
        super(message)
        this.code = code
        this.capability = capability
    }

    protected override func getClassName(): String { "TlsContextException" }
}

/*
 * Frozen protocol policy. Compression, renegotiation, null/anonymous ciphers
 * and 0-RTT are off in every profile and are not configurable.
 */
public struct TlsSecurityPolicy {
    public let profile: TlsSecurityProfile
    public let minimumVersion: TlsVersion
    public let maximumVersion: TlsVersion

    init(profile: TlsSecurityProfile, minimumVersion: TlsVersion, maximumVersion: TlsVersion) {
        this.profile = profile
        this.minimumVersion = minimumVersion
        this.maximumVersion = maximumVersion
    }

    public static func forProfile(profile: TlsSecurityProfile): TlsSecurityPolicy {
        match (profile) {
            case TlsSecurityProfile.StrictTls13 =>
                TlsSecurityPolicy(profile, TlsVersion.Tls13, TlsVersion.Tls13)
            case _ => TlsSecurityPolicy(profile, TlsVersion.Tls12, TlsVersion.Tls13)
        }
    }

    public prop compressionEnabled: Bool { get() { false } }
    public prop renegotiationEnabled: Bool { get() { false } }
    public prop nullOrAnonymousCiphersEnabled: Bool { get() { false } }
    public prop zeroRttEnabled: Bool { get() { false } }
}

/* One immutable manifest per provider instance; equal build data is not ownership. */
public class TlsProviderManifest {
    public let providerId: String
    public let version: String
    public let fingerprint: String
    public let backend: String
    public let patchLevel: String
    private let capabilityBits: UInt64

    public init(providerId: String, version: String, fingerprint: String, backend: String,
        patchLevel: String, capabilityBits: UInt64) {
        if (providerId.isEmpty() || version.isEmpty() || fingerprint.isEmpty() ||
            backend.isEmpty() || patchLevel.isEmpty()) {
            throw IllegalArgumentException("TLS provider manifest fields must not be empty")
        }
        this.providerId = providerId
        this.version = version
        this.fingerprint = fingerprint
        this.backend = backend
        this.patchLevel = patchLevel
        this.capabilityBits = capabilityBits
    }

    /* Capability bits use the documented ABI numbering (see wirestack-tls.md). */
    public func supports(capability: TlsCapability): Bool {
        let mask = providerCapabilityMask(capability)
        /* A platform-only capability is never a provider claim. */
        mask != 0u64 && (capabilityBits & mask) != 0u64
    }

    public func sameProviderInstance(other: TlsProviderManifest): Bool { refEq(this, other) }
}

/*
 * Provider capability bits. The values are the ones the selected provider
 * archive reports through its ABI, so no mapping table can drift. System
 * trust, hardware keys and network binding are platform facts, not provider
 * claims, and are therefore not part of this mask.
 */
func providerCapabilityMask(capability: TlsCapability): UInt64 {
    match (capability) {
        case TlsCapability.CustomRoots => 1u64 << 0
        case TlsCapability.ClientCertificate => 1u64 << 1
        case TlsCapability.ServerMode => 1u64 << 2
        case TlsCapability.Tls12 => 1u64 << 3
        case TlsCapability.Tls13 => 1u64 << 4
        case TlsCapability.Http2 => 1u64 << 5
        case TlsCapability.ExternalSigner => 1u64 << 6
        case TlsCapability.ExternalDecryptor => 1u64 << 9
        case TlsCapability.KeyLog => 1u64 << 10
        /* Platform facts and provider-internal services have no provider bit. */
        case TlsCapability.SystemTrust => 0u64
        case TlsCapability.HardwareKeys => 0u64
        case TlsCapability.NetworkBinding => 0u64
    }
}

/* Immutable, handle-free build identity of a provider instance. */
public class TlsRuntimeSnapshot {
    public let provider: TlsProviderManifest
    public let targetTriple: String
    public let buildFingerprint: String
    public let externalOpenSslDependency: Bool
    public let trustBackend: String
    private let ownedTlsVersions: Array<String>
    private let ownedHttpVersions: Array<String>
    private let ownedFeatureFlags: Array<String>

    public init(provider: TlsProviderManifest, targetTriple: String, buildFingerprint: String,
        externalOpenSslDependency: Bool, trustBackend: String, supportedTlsVersions: Array<String>,
        httpVersions: Array<String>, featureFlags: Array<String>) {
        this.provider = provider
        this.targetTriple = targetTriple
        this.buildFingerprint = buildFingerprint
        this.externalOpenSslDependency = externalOpenSslDependency
        this.trustBackend = trustBackend
        this.ownedTlsVersions = supportedTlsVersions.clone()
        this.ownedHttpVersions = httpVersions.clone()
        this.ownedFeatureFlags = featureFlags.clone()
    }

    public prop supportedTlsVersions: Array<String> { get() { ownedTlsVersions.clone() } }
    public prop httpVersions: Array<String> { get() { ownedHttpVersions.clone() } }
    public prop featureFlags: Array<String> { get() { ownedFeatureFlags.clone() } }
}

/* Provider capability view. */
public class TlsCapabilities {
    public let manifest: TlsProviderManifest
    private let bits: UInt64

    private init(manifest: TlsProviderManifest, bits: UInt64) { this.manifest = manifest; this.bits = bits }

    /* Derives the view from a manifest plus platform trust availability. */
    public static func fromManifest(manifest: TlsProviderManifest,
        systemTrustAvailable!: Bool = false): TlsCapabilities {
        var value: UInt64 = 0u64
        for (capability in [
            TlsCapability.CustomRoots, TlsCapability.ClientCertificate, TlsCapability.ServerMode,
            TlsCapability.Tls12, TlsCapability.Tls13, TlsCapability.Http2,
            TlsCapability.ExternalSigner, TlsCapability.ExternalDecryptor, TlsCapability.KeyLog
        ]) {
            if (manifest.supports(capability)) { value |= providerCapabilityMask(capability) }
        }
        /*
         * Platform facts get a bit of their own outside the provider numbering;
         * a provider claim can never make system trust available.
         */
        if (systemTrustAvailable) { value |= TlsCapabilities.SystemTrustBit }
        TlsCapabilities(manifest, value)
    }

    private static let SystemTrustBit: UInt64 = 1u64 << 32
    private static let HardwareKeysBit: UInt64 = 1u64 << 33
    private static let NetworkBindingBit: UInt64 = 1u64 << 34

    public func supports(capability: TlsCapability): Bool {
        let platform = match (capability) {
            case TlsCapability.SystemTrust => TlsCapabilities.SystemTrustBit
            case TlsCapability.HardwareKeys => TlsCapabilities.HardwareKeysBit
            case TlsCapability.NetworkBinding => TlsCapabilities.NetworkBindingBit
            case _ => 0u64
        }
        (bits & (providerCapabilityMask(capability) | platform)) != 0u64
    }
}

/* ---- shared context validation ---- */

private let NextTlsContextVersion = AtomicUInt64(1u64)

/* A checked process-unique epoch partitioning resumable state per context. */
func allocateTlsContextVersion(): UInt64 {
    var current = NextTlsContextVersion.load()
    while (true) {
        if (current == 0u64 || current == UInt64.Max) {
            throw IllegalStateException("TLS context version space is exhausted")
        }
        if (NextTlsContextVersion.compareAndSwap(current, current + 1u64)) { return current }
        current = NextTlsContextVersion.load()
    }
    throw IllegalStateException("unreachable TLS context version state")
}

func tlsVersionNumber(value: TlsVersion): Int64 {
    match (value) {
        case TlsVersion.Tls12 => 12
        case TlsVersion.Tls13 => 13
    }
}

func copyProtocolNames(values: Array<String>): Array<String> {
    Array<String>(values.size, {index => values[index]})
}

/*
 * Version rules: the range must be ordered, the profile must be respected, and
 * every version either endpoint may negotiate must be advertised by the
 * provider. Nothing is negotiated here.
 */
func validateTlsVersions(profile: TlsSecurityProfile, minimum: TlsVersion, maximum: TlsVersion,
    capabilities: TlsCapabilities): Unit {
    let lowest = tlsVersionNumber(minimum)
    let highest = tlsVersionNumber(maximum)
    if (lowest > highest) {
        throw TlsContextException(
            TlsContextErrorCode.InvalidVersionRange,
            "TLS minimum version must not exceed maximum version")
    }
    match (profile) {
        case TlsSecurityProfile.StrictTls13 =>
            if (lowest != 13 || highest != 13) {
                throw TlsContextException(TlsContextErrorCode.InvalidVersionRange,
                    "StrictTls13 only permits TLS 1.3")
            }
        case _ => ()
    }
    if (lowest <= 12) { requireTlsCapability(capabilities, TlsCapability.Tls12, "TLS 1.2") }
    if (highest >= 13) { requireTlsCapability(capabilities, TlsCapability.Tls13, "TLS 1.3") }
}

/*
 * ALPN rules: 1..255 bytes each, no duplicate, at most 4096 encoded bytes, and
 * `h2` only when the provider advertises HTTP/2.
 */
func validateTlsAlpn(values: Array<String>, capabilities: TlsCapabilities): Unit {
    var wireBytes: Int64 = 0
    for (index in 0..values.size) {
        let value = values[index]
        let encodedSize = value.toArray().size
        if (value.isEmpty() || encodedSize > 255) {
            throw TlsContextException(TlsContextErrorCode.InvalidAlpn,
                "ALPN protocol names must contain 1..255 bytes")
        }
        if (wireBytes > 4096 - encodedSize - 1) {
            throw TlsContextException(TlsContextErrorCode.InvalidAlpn,
                "ALPN protocol list must fit within 4096 encoded bytes")
        }
        wireBytes += encodedSize + 1
        for (prior in 0..index) {
            if (values[prior] == value) {
                throw TlsContextException(TlsContextErrorCode.InvalidAlpn,
                    "ALPN protocol names must not repeat")
            }
        }
        if (value == "h2") { requireTlsCapability(capabilities, TlsCapability.Http2, "HTTP/2 ALPN") }
    }
}

func requireTlsCapability(capabilities: TlsCapabilities, capability: TlsCapability,
    feature: String): Unit {
    if (!capabilities.supports(capability)) {
        throw TlsContextException(TlsContextErrorCode.UnsupportedCapability,
            "TLS capability is unavailable: ${feature}", capability: capability)
    }
}

/* ---- trust ---- */

/* Which anchors a context accepts; there is no trust-all state. */
@Derive[Equatable, ToString]
public enum TlsTrustPolicyKind {
    | System
    | CustomRoots
    | SystemPlusCustomRoots
    | PinnedPublicKeys
}

/* One bounded SHA-256 public-key pin and the scope it applies to. */
@Derive[Equatable, ToString]
public enum TlsPinScope {
    /* Only the leaf certificate's SubjectPublicKeyInfo is hashed. */
    | LeafCertificateSpki
    /* Any certificate in the presented chain may satisfy the pin. */
    | AnyCertificateSpki
}

/* A refused certificate value. */
@Derive[Equatable, ToString]
public enum TlsCertificateErrorCode {
    | EmptyChain
    | ChainTooLong
    | CertificateTooLarge
    | ChainTooLarge
    | DuplicateCertificate
    | InvalidLimit
}

public class TlsCertificateException <: Exception {
    public let code: TlsCertificateErrorCode

    public init(code: TlsCertificateErrorCode, message: String) {
        super(message)
        this.code = code
    }

    protected override func getClassName(): String { "TlsCertificateException" }
}

/* Bounds applied to caller-supplied chain material before any parsing. */
public struct TlsCertificateLimits {
    public let maximumChainLength: Int64
    public let maximumCertificateBytes: Int64
    public let maximumChainBytes: Int64

    public init(maximumChainLength!: Int64 = 16, maximumCertificateBytes!: Int64 = 256 * 1024,
        maximumChainBytes!: Int64 = 1024 * 1024) {
        if (maximumChainLength <= 0 || maximumCertificateBytes <= 0 || maximumChainBytes <= 0) {
            throw TlsCertificateException(TlsCertificateErrorCode.InvalidLimit,
                "certificate limits must be positive")
        }
        this.maximumChainLength = maximumChainLength
        this.maximumCertificateBytes = maximumCertificateBytes
        this.maximumChainBytes = maximumChainBytes
    }
}

/* One DER certificate. The bytes are copied; the caller's array stays theirs. */
public class TlsCertificate {
    private let der: Array<Byte>

    public init(der: Array<Byte>, limits!: TlsCertificateLimits = TlsCertificateLimits()) {
        if (der.isEmpty() || der.size > limits.maximumCertificateBytes) {
            throw TlsCertificateException(TlsCertificateErrorCode.CertificateTooLarge,
                "certificate must contain 1..${limits.maximumCertificateBytes} DER bytes")
        }
        this.der = der.clone()
    }

    /* Returns an owned copy so the stored certificate is immutable. */
    public func derBytes(): Array<Byte> { der.clone() }

    public prop size: Int64 { get() { der.size } }
}

/*
 * An ordered leaf-first chain. Length, per-certificate size, aggregate size and
 * duplicate identity are checked here, before an engine sees the material.
 */
public class TlsCertificateChain {
    private let entries: Array<TlsCertificate>

    public init(chain: Array<TlsCertificate>,
        limits!: TlsCertificateLimits = TlsCertificateLimits()) {
        if (chain.isEmpty()) {
            throw TlsCertificateException(TlsCertificateErrorCode.EmptyChain,
                "a certificate chain requires at least one certificate")
        }
        if (chain.size > limits.maximumChainLength) {
            throw TlsCertificateException(TlsCertificateErrorCode.ChainTooLong,
                "certificate chain exceeds ${limits.maximumChainLength} certificates")
        }
        var total: Int64 = 0
        for (index in 0..chain.size) {
            let size = chain[index].size
            if (size > limits.maximumCertificateBytes) {
                throw TlsCertificateException(TlsCertificateErrorCode.CertificateTooLarge,
                    "certificate exceeds ${limits.maximumCertificateBytes} DER bytes")
            }
            total += size
            if (total > limits.maximumChainBytes) {
                throw TlsCertificateException(TlsCertificateErrorCode.ChainTooLarge,
                    "certificate chain exceeds ${limits.maximumChainBytes} DER bytes")
            }
            for (prior in 0..index) {
                if (chain[prior].derBytes() == chain[index].derBytes()) {
                    throw TlsCertificateException(TlsCertificateErrorCode.DuplicateCertificate,
                        "a certificate chain must not repeat a certificate")
                }
            }
        }
        this.entries = chain.clone()
    }

    public func certificates(): Array<TlsCertificate> { entries.clone() }

    func leaf(): TlsCertificate { entries[0] }

    public prop size: Int64 { get() { entries.size } }
}

/* A bounded SHA-256 SubjectPublicKeyInfo pin. */
public class TlsSubjectPublicKeyPin {
    private let digest: Array<Byte>
    public let scope: TlsPinScope

    public init(digest: Array<Byte>, scope!: TlsPinScope = TlsPinScope.LeafCertificateSpki) {
        if (digest.size != 32) {
            throw IllegalArgumentException("an SPKI SHA-256 pin requires exactly 32 bytes")
        }
        this.digest = digest.clone()
        this.scope = scope
    }

    public func digestBytes(): Array<Byte> { digest.clone() }
}

/*
 * Pool partition for this policy: canonical custom anchor/pin material and,
 * for captured system roots, the identity of that immutable capture. Capturing
 * the same path again starts a distinct partition even if its bytes are unchanged.
 */
public class TlsTrustPolicy {
    public let kind: TlsTrustPolicyKind
    private let rootChain: ?TlsCertificateChain
    private let pins: Array<TlsSubjectPublicKeyPin>
    private let systemTrust: ?TlsSystemTrustSource
    let contextIdentity: String

    private init(kind: TlsTrustPolicyKind, customRoots: ?TlsCertificateChain,
        pins: Array<TlsSubjectPublicKeyPin>, contextIdentity: String,
        systemSource!: ?TlsSystemTrustSource = None) {
        this.kind = kind
        this.rootChain = customRoots
        this.pins = pins
        this.systemTrust = systemSource
        this.contextIdentity = contextIdentity
    }

    /* The selected platform snapshot, when the policy is a system policy. */
    public func systemSource(): ?TlsSystemTrustSource { systemTrust }

    /* Selects system trust without a source. Builders require an explicit
     * systemSnapshot instead; this policy never discovers roots implicitly. */
    public static func system(): TlsTrustPolicy {
        TlsTrustPolicy(TlsTrustPolicyKind.System, None, Array<TlsSubjectPublicKeyPin>(),
            trustIdentity("system", Array<TlsCertificate>(), Array<TlsSubjectPublicKeyPin>()))
    }

    /*
     * Platform trust from one caller-selected snapshot. The snapshot is
     * required: there is no path here that verifies against an empty anchor set,
     * and the snapshot identity participates in the context identity.
     */
    public static func systemSnapshot(source: TlsSystemTrustSource): TlsTrustPolicy {
        TlsTrustPolicy(TlsTrustPolicyKind.System, None, Array<TlsSubjectPublicKeyPin>(),
            trustIdentity("system:${source.sourceIdentity}", Array<TlsCertificate>(),
                Array<TlsSubjectPublicKeyPin>()), systemSource: Some(source))
    }

    /* Only the caller-supplied anchors are trusted. */
    public static func customRoots(chain: TlsCertificateChain): TlsTrustPolicy {
        TlsTrustPolicy(TlsTrustPolicyKind.CustomRoots, Some(chain), Array<TlsSubjectPublicKeyPin>(),
            trustIdentity("custom", chain.certificates(), Array<TlsSubjectPublicKeyPin>()))
    }

    /* Platform anchors plus caller-supplied anchors. */
    public static func systemPlusCustomRoots(source: TlsSystemTrustSource, chain: TlsCertificateChain): TlsTrustPolicy {
        TlsTrustPolicy(TlsTrustPolicyKind.SystemPlusCustomRoots, Some(chain),
            Array<TlsSubjectPublicKeyPin>(),
            trustIdentity("system+custom:${source.sourceIdentity}", chain.certificates(),
                Array<TlsSubjectPublicKeyPin>()), systemSource: Some(source))
    }

    /* Public-key pinning: the chain must still verify; a pin is not a bypass. */
    public static func pinnedPublicKeys(pins: Array<TlsSubjectPublicKeyPin>): TlsTrustPolicy {
        if (pins.isEmpty()) {
            throw IllegalArgumentException("public-key pinning requires at least one pin")
        }
        if (pins.size > 32) {
            throw IllegalArgumentException("at most 32 public-key pins are supported")
        }
        TlsTrustPolicy(TlsTrustPolicyKind.PinnedPublicKeys, None, pins.clone(),
            trustIdentity("pinned", Array<TlsCertificate>(), pins))
    }

    public func pinsSnapshot(): Array<TlsSubjectPublicKeyPin> { pins.clone() }

    public func customRootsSnapshot(): ?TlsCertificateChain { rootChain }
}

/*
 * A stable content identity over the policy shape and its exact material. It is
 * a canonical rendering, not a digest: it needs no cryptography (this package
 * links none) and two distinct anchor sets can never produce equal text.
 */
private func trustIdentity(kind: String, chain: Array<TlsCertificate>,
    pins: Array<TlsSubjectPublicKeyPin>): String {
    var text = kind
    text += "|roots=${chain.size}"
    for (certificate in chain) {
        text += "|"
        for (value in certificate.derBytes()) { text += hexByte(value) }
    }
    text += "|pins=${pins.size}"
    for (pin in pins) {
        text += "|"
        for (value in pin.digestBytes()) { text += hexByte(value) }
    }
    text
}

private func hexByte(value: Byte): String {
    let digits = "0123456789abcdef"
    let raw = UInt64(value)
    "${digits[Int64((raw >> 4) & 0xf)]}${digits[Int64(raw & 0xf)]}"
}

/* ---- local identity ---- */

private enum TlsPrivateKeyStorage {
    | Pkcs8(Array<Byte>)
    | External(TlsExternalKey)
    | Closed
}

/* A private key reference. Closing it clears local PKCS#8 bytes or drops the
 * external binding; it never closes a borrowed external service. */
public class TlsPrivateKey <: Resource {
    private let gate = Monitor()
    private var storage: TlsPrivateKeyStorage

    private init(storage: TlsPrivateKeyStorage) { this.storage = storage }

    // The object and its monitor exist before any private bytes are copied.
    private init(bytes: Array<Byte>) { storage = TlsPrivateKeyStorage.Pkcs8(bytes.clone()) }

    /* Copies the caller's key so later mutation of their array cannot matter. */
    public static func pkcs8(bytes: Array<Byte>): TlsPrivateKey {
        if (bytes.isEmpty()) {
            throw IllegalArgumentException("a PKCS#8 private key must not be empty")
        }
        TlsPrivateKey(bytes)
    }

    public static func external(provider: TlsProvider, spkiDer: Array<Byte>, algorithms: Array<TlsSignatureAlgorithm>,
        signer: TlsExternalSigner, decryptor!: ?TlsExternalDecryptor = None): TlsPrivateKey {
        TlsPrivateKey(TlsPrivateKeyStorage.External(TlsExternalKey(provider, spkiDer, algorithms, signer, decryptor)))
    }

    /** Returns opaque, immutable provider installation metadata, not a service. */
    public func externalBinding(): ?TlsExternalKey {
        synchronized(gate) {
            match (storage) {
                case TlsPrivateKeyStorage.External(key) => Some(key)
                case TlsPrivateKeyStorage.Pkcs8(_) => None
                case TlsPrivateKeyStorage.Closed => throw IllegalStateException("TLS private key is closed")
            }
        }
    }

    func validateExternalLeaf(leaf: TlsCertificate): Unit {
        let external = synchronized(gate) {
            if (let TlsPrivateKeyStorage.External(key) <- storage) { Some(key) } else { None<TlsExternalKey> }
        }
        if (let Some(key) <- external) { key.validateLeaf(leaf) }
    }

    /*
     * Structural access for a TLS provider only. The callback borrows a
     * temporary copy that this method zeroes before returning or rethrowing.
     * The retained key is never exposed.
     */
    public func withPkcs8<T>(body: (Array<Byte>) -> T): T {
        synchronized(gate) {
            let copy = match (storage) {
                case TlsPrivateKeyStorage.Pkcs8(bytes) => bytes.clone()
                case TlsPrivateKeyStorage.External(_) => throw IllegalStateException("An external key has no PKCS#8 bytes")
                case TlsPrivateKeyStorage.Closed => throw IllegalStateException("TLS private key is closed")
            }
            try {
                body(copy)
            } finally {
                for (index in 0..copy.size) { copy[index] = 0 }
            }
        }
    }

    public func close(): Unit {
        synchronized(gate) {
            if (let TlsPrivateKeyStorage.Pkcs8(bytes) <- storage) {
                for (index in 0..bytes.size) { bytes[index] = 0 }
            }
            storage = TlsPrivateKeyStorage.Closed
        }
    }

    public func isClosed(): Bool {
        synchronized(gate) { if (let TlsPrivateKeyStorage.Closed <- storage) { true } else { false } }
    }

    func snapshot(capabilities: TlsCapabilities, server: Bool, minimum: TlsVersion): TlsPrivateKey {
        synchronized(gate) {
            match (storage) {
                case TlsPrivateKeyStorage.Pkcs8(bytes) => TlsPrivateKey.pkcs8(bytes)
                case TlsPrivateKeyStorage.External(key) =>
                    key.checkContext(capabilities, server, minimum)
                    TlsPrivateKey(TlsPrivateKeyStorage.External(key))
                case TlsPrivateKeyStorage.Closed => throw IllegalStateException("TLS private key is closed")
            }
        }
    }
}

/*
 * A certificate chain bound to its private key.
 *
 * The bound provider checks an external key against the leaf here. For
 * PKCS#8, the selected provider checks the key when configuring an engine.
 * Association never establishes certificate trust or proof of possession.
 */
public class TlsLocalIdentity {
    public let certificateChain: TlsCertificateChain
    public let privateKey: TlsPrivateKey
    /* Stable content identity; equal material yields equal text. */
    public let contextIdentity: String

    public init(certificateChain: TlsCertificateChain, privateKey: TlsPrivateKey) {
        privateKey.validateExternalLeaf(certificateChain.leaf())
        this.certificateChain = certificateChain
        this.privateKey = privateKey
        var text = "chain=${certificateChain.size}"
        for (certificate in certificateChain.certificates()) {
            for (value in certificate.derBytes()) { text += hexByte(value) }
            text += "|"
        }
        contextIdentity = text
    }

    private init(source: TlsLocalIdentity, capabilities: TlsCapabilities, server: Bool, minimum: TlsVersion) {
        certificateChain = source.certificateChain
        contextIdentity = source.contextIdentity
        privateKey = source.privateKey.snapshot(capabilities, server, minimum)
    }

    /* Preserve the validated public material and snapshot the private reference. */
    func snapshot(capabilities: TlsCapabilities, server: Bool, minimum: TlsVersion): TlsLocalIdentity {
        TlsLocalIdentity(this, capabilities, server, minimum)
    }
}

/* ---- client and server contexts ---- */

/*
 * Immutable, concurrently shareable client configuration.
 *
 * A context is a validated description: it holds no engine, no handle and no
 * transport, so sharing it across threads and connections is safe.
 */
public class TlsClientContext {
    public let capabilities: TlsCapabilities
    public let security: TlsSecurityPolicy
    public let trust: TlsTrustPolicy
    /* Set only for mutual TLS. */
    public let identity: ?TlsLocalIdentity
    /* Checked process-unique epoch partitioning resumable state. */
    public let contextVersion: UInt64
    /* Present only in an explicit test-keylog provider build. */
    public let keyLogEnabled: Bool
    /*
     * Offers ALPN but does not require the peer to select one. Only an adaptive
     * HTTP caller that can honour either protocol needs this; every other
     * context keeps the strict rule that an absent selection fails.
     */
    public let alpnOptional: Bool
    private let protocolNames: Array<String>

    private init(capabilities: TlsCapabilities, security: TlsSecurityPolicy, trust: TlsTrustPolicy,
        identity: ?TlsLocalIdentity, protocolNames: Array<String>, contextVersion: UInt64,
        keyLogEnabled: Bool, alpnOptional: Bool) {
        this.capabilities = capabilities
        this.security = security
        this.trust = trust
        this.identity = identity
        this.protocolNames = copyProtocolNames(protocolNames)
        this.contextVersion = contextVersion
        this.keyLogEnabled = keyLogEnabled
        this.alpnOptional = alpnOptional
    }

    /* A builder bound to one provider instance's manifest and capabilities. */
    public static func builder(capabilities: TlsCapabilities): TlsClientContextBuilder {
        TlsClientContextBuilder(capabilities)
    }

    public func alpnProtocols(): Array<String> { copyProtocolNames(protocolNames) }

    /* A named TLS service, not its transient TCP address. Length-delimit all
     * variable-width fields. No service port means no automatic ticket lookup. */
    public func sessionKey(reference: TlsReferenceIdentity, serverName: ?String, port: UInt16): TlsSessionKey {
        if (port == 0) { throw IllegalArgumentException("a TLS service port must be nonzero") }
        let kind = match (reference) { case TlsReferenceIdentity.Dns(_) => "dns"; case TlsReferenceIdentity.Ip(_) => "ip" }
        let host = reference.text
        let sni = match (serverName) {
            case Some(name) =>
                let canonical = TlsReferenceIdentity.Dns(name).text
                "s${canonical.size}:${canonical}"
            case None => "n"
        }
        /* Optionality is part of the negotiation profile: two contexts that
         * differ here cannot share resumable state. */
        var protocols = if (alpnOptional) { "optional|" } else { "required|" }
        for (name in protocolNames) { protocols += "${name.size}:${name}" }
        let client = match (identity) { case Some(id) => id.contextIdentity; case None => "" }
        let provider = capabilities.manifest
        TlsSessionKey("${port}:${kind}:${host.size}:${host}${sni}", protocols, trust.contextIdentity, client,
            "${provider.providerId.size}:${provider.providerId}${provider.fingerprint}",
            "${securityProfile}:${minimumVersion}:${maximumVersion}", contextVersion)
    }

    public prop securityProfile: TlsSecurityProfile { get() { security.profile } }
    public prop minimumVersion: TlsVersion { get() { security.minimumVersion } }
    public prop maximumVersion: TlsVersion { get() { security.maximumVersion } }

    internal static func create(capabilities: TlsCapabilities, security: TlsSecurityPolicy,
        trust: TlsTrustPolicy, identity: ?TlsLocalIdentity, protocolNames: Array<String>,
        contextVersion: UInt64, keyLogEnabled: Bool, alpnOptional: Bool): TlsClientContext {
        TlsClientContext(capabilities, security, trust, identity, protocolNames, contextVersion,
            keyLogEnabled, alpnOptional)
    }
}

/* Immutable, concurrently shareable server configuration. */
public class TlsServerContext {
    public let capabilities: TlsCapabilities
    public let security: TlsSecurityPolicy
    public let identity: TlsLocalIdentity
    public let clientAuthentication: ClientAuthentication
    public let clientTrust: ?TlsTrustPolicy
    public let contextVersion: UInt64
    public let keyLogEnabled: Bool
    private let protocolNames: Array<String>

    private init(capabilities: TlsCapabilities, security: TlsSecurityPolicy, identity: TlsLocalIdentity,
        clientAuthentication: ClientAuthentication, clientTrust: ?TlsTrustPolicy,
        protocolNames: Array<String>, contextVersion: UInt64, keyLogEnabled: Bool) {
        this.capabilities = capabilities
        this.security = security
        this.identity = identity
        this.clientAuthentication = clientAuthentication
        this.clientTrust = clientTrust
        this.protocolNames = copyProtocolNames(protocolNames)
        this.contextVersion = contextVersion
        this.keyLogEnabled = keyLogEnabled
    }

    public static func builder(capabilities: TlsCapabilities): TlsServerContextBuilder {
        TlsServerContextBuilder(capabilities)
    }

    public func alpnProtocols(): Array<String> { copyProtocolNames(protocolNames) }

    /** Creates an independently owned identity snapshot and a fresh context
     * epoch. No wire or external key operation is started. The returned
     * private key copy belongs to the caller; release it after all pinned
     * handshakes have retired. */
    public func prepareReplacement(provider: TlsProvider): TlsServerContext {
        if (!provider.manifest().sameProviderInstance(capabilities.manifest)) {
            throw TlsException(TlsErrorCode.ProviderMismatch, "TLS server context belongs to another provider")
        }
        let validator = (provider as TlsServerContextPreflight).getOrThrow({ =>
            TlsException(TlsErrorCode.UnsupportedCapability, "TLS provider cannot validate a server context offline")
        })
        let snapshot = identity.snapshot(capabilities, true, minimumVersion)
        try {
            let prepared = TlsServerContext(capabilities, security, snapshot, clientAuthentication,
                clientTrust, protocolNames, allocateTlsContextVersion(), keyLogEnabled)
            validator.validateServerContext(prepared)
            prepared
        } catch (failure: Exception) { snapshot.privateKey.close(); throw failure }
          catch (failure: Error) { snapshot.privateKey.close(); throw failure }
    }

    public prop securityProfile: TlsSecurityProfile { get() { security.profile } }
    public prop minimumVersion: TlsVersion { get() { security.minimumVersion } }
    public prop maximumVersion: TlsVersion { get() { security.maximumVersion } }

    internal static func create(capabilities: TlsCapabilities, security: TlsSecurityPolicy,
        identity: TlsLocalIdentity, clientAuthentication: ClientAuthentication,
        clientTrust: ?TlsTrustPolicy, protocolNames: Array<String>, contextVersion: UInt64,
        keyLogEnabled: Bool): TlsServerContext {
        TlsServerContext(capabilities, security, identity, clientAuthentication, clientTrust,
            protocolNames, contextVersion, keyLogEnabled)
    }
}

/*
 * Client context builder. Validates provider capabilities, version range,
 * ALPN, trust policy shape, caller-selected system snapshot presence and
 * external identity rules before building; provider-side checks such as native
 * certificate/key parsing and loading run when an engine is created.
 */
public class TlsClientContextBuilder {
    private let capabilities: TlsCapabilities
    private var profile = TlsSecurityProfile.Modern
    private var minimum = TlsVersion.Tls12
    private var maximum = TlsVersion.Tls13
    // Bare system policy preserves UnsupportedCapability when SystemTrust is
    // absent and fails MissingTrust when no caller snapshot was supplied.
    private var trustRequirement: ?TlsTrustPolicy = Some(TlsTrustPolicy.system())
    private var identityRequirement: ?TlsLocalIdentity = None
    private var keyLogger = false
    private var protocols = Array<String>()
    private var optionalAlpn = false

    internal init(capabilities: TlsCapabilities) {
        this.capabilities = capabilities
    }

    public func securityProfile(value: TlsSecurityProfile): TlsClientContextBuilder {
        profile = value
        match (value) {
            case TlsSecurityProfile.StrictTls13 =>
                minimum = TlsVersion.Tls13
                maximum = TlsVersion.Tls13
            case _ =>
                minimum = TlsVersion.Tls12
                maximum = TlsVersion.Tls13
        }
        this
    }

    public func versions(minimum: TlsVersion, maximum: TlsVersion): TlsClientContextBuilder {
        this.minimum = minimum
        this.maximum = maximum
        this
    }

    public func trust(policy: TlsTrustPolicy): TlsClientContextBuilder {
        trustRequirement = Some(policy)
        this
    }

    public func identity(identity: TlsLocalIdentity): TlsClientContextBuilder {
        identityRequirement = Some(identity)
        this
    }

    /*
     * Requests the explicit test-keylog hook. It is refused unless the selected
     * provider advertises the capability, which a release provider never does.
     */
    public func withKeyLog(): TlsClientContextBuilder {
        keyLogger = true
        this
    }

    public func alpn(protocols: Array<String>): TlsClientContextBuilder {
        this.protocols = copyProtocolNames(protocols)
        this
    }

    /*
     * Offers the same ALPN list without requiring a selection. Use this only
     * when the caller can honour any protocol it offered; an empty offer stays
     * a strict empty offer, so this never invents a protocol.
     */
    public func optionalAlpnSelection(): TlsClientContextBuilder {
        if (protocols.isEmpty()) {
            throw TlsContextException(TlsContextErrorCode.InvalidAlpn,
                "optional ALPN selection requires a non-empty offer")
        }
        optionalAlpn = true
        this
    }

    public func build(): TlsClientContext {
        validateTlsVersions(profile, minimum, maximum, capabilities)
        validateTlsAlpn(protocols, capabilities)
        let resolvedTrust: TlsTrustPolicy = match (trustRequirement) {
            case Some(policy) => policy
            case None => throw TlsContextException(TlsContextErrorCode.MissingTrust,
                "TLS client context requires a trust policy")
        }
        validateTlsTrust(resolvedTrust, capabilities)
        let ownedIdentity: ?TlsLocalIdentity = match (identityRequirement) {
            case Some(value) =>
                requireTlsCapability(capabilities, TlsCapability.ClientCertificate,
                    "client identity")
                Some<TlsLocalIdentity>(value.snapshot(capabilities, false, minimum))
            case None => None<TlsLocalIdentity>
        }
        try {
            if (keyLogger) {
                requireTlsCapability(capabilities, TlsCapability.KeyLog, "test-build TLS key logging")
            }
            TlsClientContext.create(capabilities, TlsSecurityPolicy(profile, minimum, maximum),
                resolvedTrust, ownedIdentity, protocols, allocateTlsContextVersion(), keyLogger, optionalAlpn)
        } catch (failure: Exception) {
            if (let Some(identity) <- ownedIdentity) { identity.privateKey.close() }
            throw failure
        } catch (failure: Error) {
            if (let Some(identity) <- ownedIdentity) { identity.privateKey.close() }
            throw failure
        }
    }
}

/*
 * Server context builder. A server context always has an identity; mutual TLS
 * additionally requires a client trust policy, and that policy is validated
 * exactly like a client's.
 */
public class TlsServerContextBuilder {
    private let capabilities: TlsCapabilities
    private var profile = TlsSecurityProfile.Modern
    private var minimum = TlsVersion.Tls12
    private var maximum = TlsVersion.Tls13
    private var identityRequirement: ?TlsLocalIdentity = None
    private var authentication = ClientAuthentication.None
    private var trustRequirement: ?TlsTrustPolicy = None
    private var keyLogger = false
    private var protocols = Array<String>()

    internal init(capabilities: TlsCapabilities) {
        this.capabilities = capabilities
    }

    public func securityProfile(value: TlsSecurityProfile): TlsServerContextBuilder {
        profile = value
        match (value) {
            case TlsSecurityProfile.StrictTls13 =>
                minimum = TlsVersion.Tls13
                maximum = TlsVersion.Tls13
            case _ =>
                minimum = TlsVersion.Tls12
                maximum = TlsVersion.Tls13
        }
        this
    }

    public func versions(minimum: TlsVersion, maximum: TlsVersion): TlsServerContextBuilder {
        this.minimum = minimum
        this.maximum = maximum
        this
    }

    public func identity(identity: TlsLocalIdentity): TlsServerContextBuilder {
        identityRequirement = Some(identity)
        this
    }

    public func clientAuthentication(value: ClientAuthentication): TlsServerContextBuilder {
        authentication = value
        this
    }

    public func clientTrust(policy: TlsTrustPolicy): TlsServerContextBuilder {
        trustRequirement = Some(policy)
        this
    }

    public func withKeyLog(): TlsServerContextBuilder {
        keyLogger = true
        this
    }

    public func alpn(protocols: Array<String>): TlsServerContextBuilder {
        this.protocols = copyProtocolNames(protocols)
        this
    }

    public func build(): TlsServerContext {
        requireTlsCapability(capabilities, TlsCapability.ServerMode, "TLS server mode")
        validateTlsVersions(profile, minimum, maximum, capabilities)
        validateTlsAlpn(protocols, capabilities)
        let resolvedIdentity: TlsLocalIdentity = match (identityRequirement) {
            case Some(value) => value
            case None => throw TlsContextException(TlsContextErrorCode.MissingIdentity,
                "TLS server context requires a local identity")
        }
        var resolvedTrust: ?TlsTrustPolicy = None<TlsTrustPolicy>
        match (authentication) {
            case ClientAuthentication.None => ()
            case _ =>
                let policy: TlsTrustPolicy = match (trustRequirement) {
                    case Some(value) => value
                    case None => throw TlsContextException(TlsContextErrorCode.MissingTrust,
                        "TLS server client authentication requires a trust policy")
                }
                validateTlsTrust(policy, capabilities)
                requireTlsCapability(capabilities, TlsCapability.ClientCertificate,
                    "TLS client certificate authentication")
                resolvedTrust = Some(policy)
        }
        if (keyLogger) {
            requireTlsCapability(capabilities, TlsCapability.KeyLog, "test-build TLS key logging")
        }
        TlsServerContext.create(capabilities, TlsSecurityPolicy(profile, minimum, maximum),
            resolvedIdentity.snapshot(capabilities, true, minimum), authentication, resolvedTrust, protocols,
            allocateTlsContextVersion(), keyLogger)
    }
}

private func validateTlsTrust(policy: TlsTrustPolicy, capabilities: TlsCapabilities): Unit {
    match (policy.kind) {
        case TlsTrustPolicyKind.System =>
            requireTlsCapability(capabilities, TlsCapability.SystemTrust, "system trust")
            requireSystemTrustSource(policy)
        case TlsTrustPolicyKind.CustomRoots =>
            requireTlsCapability(capabilities, TlsCapability.CustomRoots, "custom roots")
        case TlsTrustPolicyKind.SystemPlusCustomRoots =>
            requireTlsCapability(capabilities, TlsCapability.SystemTrust, "system trust")
            requireTlsCapability(capabilities, TlsCapability.CustomRoots, "custom roots")
            requireSystemTrustSource(policy)
        /* A pin is not a trust bypass: the chain must still verify. */
        case TlsTrustPolicyKind.PinnedPublicKeys => ()
    }
}

private func requireSystemTrustSource(policy: TlsTrustPolicy): Unit {
    if (policy.systemSource().isNone()) {
        throw TlsContextException(TlsContextErrorCode.MissingTrust,
            "system trust requires a caller-selected CA snapshot")
    }
}
