/*
 * Caller-owned TLS key operations, resumable sessions, SNI routing and
 * system-trust sources.
 *
 * Adapted from Wirestack `src/private_key_contract.cj`,
 * `src/internal/tls_engine/session.cj` and `src/internal/tls_engine/server_name.cj`
 * at commit d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-tls.md).
 *
 * Changed for Oros: the package is `oros.tls`; the Wirestack root aliases and
 * the native handle machinery are absent, so these values are pure data and
 * callbacks. Session entries are keyed by a secret-free partition and bounded
 * by entry, per-session and total byte ceilings. SNI routing is exact-match and
 * refuses to fall back to an unrelated certificate. The system-trust source is
 * a caller-selected snapshot: this library never searches the file system on
 * its own and never proceeds with an empty anchor set.
 */

package oros.tls

import std.collection.ArrayList
import std.deriving.Derive
import std.fs.{Directory, FileInfo, FSException, canonicalize, exists}
import std.sync.Monitor
import oros.env.nonEmptyVariable
import oros.fs.capture.{RegularFileCapture, captureRegularFile}
import oros.io.IOOptions
import oros.time.{Clock, MonotonicInstant, SystemClock}

/* ---- external key operations ---- */

/* Signature schemes the provider can delegate, numbered as its ABI does. */
@Derive[Equatable, ToString]
public enum TlsSignatureAlgorithm {
    | RsaPssRsaeSha256
    | RsaPssRsaeSha384
    | RsaPssRsaeSha512
    | RsaPkcs1Sha256
    | RsaPkcs1Sha384
    | RsaPkcs1Sha512
    | EcdsaSecp256r1Sha256
    | EcdsaSecp384r1Sha384
    | EcdsaSecp521r1Sha512
    | Ed25519

    /* The provider ABI code for this scheme. */
    public prop code: Int32 {
        get() {
            match (this) {
                case RsaPssRsaeSha256 => 0x0804
                case RsaPssRsaeSha384 => 0x0805
                case RsaPssRsaeSha512 => 0x0806
                case RsaPkcs1Sha256 => 0x0401
                case RsaPkcs1Sha384 => 0x0501
                case RsaPkcs1Sha512 => 0x0601
                case EcdsaSecp256r1Sha256 => 0x0403
                case EcdsaSecp384r1Sha384 => 0x0503
                case EcdsaSecp521r1Sha512 => 0x0603
                case Ed25519 => 0x0807
            }
        }
    }

    public static func fromCode(code: Int32): ?TlsSignatureAlgorithm {
        match (code) {
            case 0x0804 => Some(RsaPssRsaeSha256)
            case 0x0805 => Some(RsaPssRsaeSha384)
            case 0x0806 => Some(RsaPssRsaeSha512)
            case 0x0401 => Some(RsaPkcs1Sha256)
            case 0x0501 => Some(RsaPkcs1Sha384)
            case 0x0601 => Some(RsaPkcs1Sha512)
            case 0x0403 => Some(EcdsaSecp256r1Sha256)
            case 0x0503 => Some(EcdsaSecp384r1Sha384)
            case 0x0603 => Some(EcdsaSecp521r1Sha512)
            case 0x0807 => Some(Ed25519)
            case _ => None
        }
    }

    func isRsa(): Bool {
        match (this) {
            case RsaPssRsaeSha256 | RsaPssRsaeSha384 | RsaPssRsaeSha512 |
                RsaPkcs1Sha256 | RsaPkcs1Sha384 | RsaPkcs1Sha512 => true
            case _ => false
        }
    }
}

/* One bounded signing request handed to a caller-owned signer. */
public struct TlsSignatureRequest {
    public let algorithm: TlsSignatureAlgorithm
    /* The exact bytes to sign; owned by the request. */
    private let input: Array<Byte>

    public init(algorithm: TlsSignatureAlgorithm, input: Array<Byte>) {
        if (input.isEmpty() || input.size > 64 * 1024) {
            throw IllegalArgumentException("a TLS signing input must contain 1..65536 bytes")
        }
        this.algorithm = algorithm
        this.input = input.clone()
    }

    public func inputBytes(): Array<Byte> { input.clone() }
}

/* A caller-owned signing service; must be thread-safe and must not block forever. */
public interface TlsExternalSigner {
    /* Returns exactly one signature, using the caller's original handshake budget. */
    func sign(request: TlsSignatureRequest, options: IOOptions): Array<Byte>
}

/*
 * One bounded RSA private operation. `RSA_RAW` and 1..1024 ciphertext bytes are
 * the only accepted shape; the provider validates and strips PKCS#1 padding.
 */
public struct TlsDecryptionRequest {
    private let ciphertext: Array<Byte>

    public init(ciphertext: Array<Byte>) {
        if (ciphertext.isEmpty() || ciphertext.size > 1024) {
            throw TlsContextException(TlsContextErrorCode.InvalidHook,
                "external decryption requires 1..1024 ciphertext bytes")
        }
        this.ciphertext = ciphertext.clone()
    }

    /* Always `RSA_RAW`; no other algorithm is representable. */
    public prop algorithm: String { get() { "RSA_RAW" } }

    public func ciphertextBytes(): Array<Byte> { ciphertext.clone() }
}

/* A caller-owned raw-RSA private-operation service. */
public interface TlsExternalDecryptor {
    /* Returns exactly the modulus-sized raw block; ownership transfers. */
    func decrypt(request: TlsDecryptionRequest, options: IOOptions): Array<Byte>
}

/** An immutable credential binding. Providers may install its public material;
 * only the TLS handshake invokes its borrowed private-key services. */
public class TlsExternalKey {
    private let owner: Object
    private let manifest: TlsProviderManifest
    private let spki: Array<Byte>
    private let algorithms: Array<TlsSignatureAlgorithm>
    let signer: TlsExternalSigner
    let decryptor: ?TlsExternalDecryptor

    init(provider: TlsProvider, spki: Array<Byte>, algorithms: Array<TlsSignatureAlgorithm>,
        signer: TlsExternalSigner, decryptor: ?TlsExternalDecryptor) {
        if (spki.isEmpty() || spki.size > 16384 || algorithms.isEmpty() || algorithms.size > 16) {
            throw TlsContextException(TlsContextErrorCode.InvalidHook, "Invalid external TLS public key or scheme count")
        }
        for (index in 0..algorithms.size) {
            for (previous in 0..index) {
                if (algorithms[index] == algorithms[previous]) {
                    throw TlsContextException(TlsContextErrorCode.InvalidHook, "Duplicate external TLS signature scheme")
                }
            }
        }
        owner = (provider as Object).getOrThrow({ =>
            TlsContextException(TlsContextErrorCode.InvalidHook, "External TLS keys require a reference provider")
        })
        this.manifest = provider.manifest()
        this.spki = spki.clone()
        this.algorithms = algorithms.clone()
        this.signer = signer
        this.decryptor = decryptor
    }

    func validateLeaf(leaf: TlsCertificate): Unit {
        let validator = (owner as TlsExternalIdentityValidator).getOrThrow({ =>
            TlsContextException(TlsContextErrorCode.InvalidHook, "Provider cannot validate external TLS identities")
        })
        validator.validateExternalIdentity(leaf, this)
    }

    public func subjectPublicKeyInfoDer(): Array<Byte> { spki.clone() }
    public func signatureAlgorithms(): Array<TlsSignatureAlgorithm> { algorithms.clone() }
    public prop hasDecryptor: Bool { get() { decryptor.isSome() } }

    func requireProvider(actual: TlsProvider): Unit {
        if (let Some(candidate) <- (actual as Object) && refEq(owner, candidate)) { return }
        throw TlsException(TlsErrorCode.ProviderMismatch, "External TLS private key belongs to another provider")
    }

    func requireAlgorithm(algorithm: TlsSignatureAlgorithm): Unit {
        for (allowed in algorithms) { if (allowed == algorithm) { return } }
        throw TlsException(TlsErrorCode.PrivateKeyFailure, "Provider requested a TLS signature scheme not bound to the key")
    }

    func checkContext(capabilities: TlsCapabilities, server: Bool, minimum: TlsVersion): Unit {
        if (!manifest.sameProviderInstance(capabilities.manifest)) {
            throw TlsContextException(TlsContextErrorCode.InvalidHook, "External key and TLS context use different providers")
        }
        requireTlsCapability(capabilities, TlsCapability.ExternalSigner, "external TLS signature")
        if (hasDecryptor) {
            if (!server || minimum != TlsVersion.Tls12) {
                throw TlsContextException(TlsContextErrorCode.InvalidHook, "Raw RSA requires a server allowing TLS 1.2")
            }
            if (!algorithms.any({ scheme => scheme.isRsa() })) {
                throw TlsContextException(TlsContextErrorCode.InvalidHook, "Raw RSA requires an RSA signing scheme")
            }
            requireTlsCapability(capabilities, TlsCapability.ExternalDecryptor, "raw RSA decryption")
        }
    }
}

/* ---- resumable sessions ---- */

/*
 * Non-secret partition key. Every dimension that changes a resumable security
 * context is part of it, so two different configurations can never share a
 * ticket.
 */
public class TlsSessionKey {
    public let serverIdentity: String
    public let alpnContext: String
    public let trustContextIdentity: String
    public let clientIdentity: String
    public let providerIdentity: String
    public let securityContext: String
    public let contextVersion: UInt64

    public init(serverIdentity: String, alpnContext: String, trustContextIdentity: String,
        clientIdentity: String, providerIdentity: String, securityContext: String,
        contextVersion: UInt64) {
        if (serverIdentity.isEmpty() || providerIdentity.isEmpty() || securityContext.isEmpty()) {
            throw IllegalArgumentException("a TLS session key requires server, provider and security identity")
        }
        this.serverIdentity = serverIdentity
        this.alpnContext = alpnContext
        this.trustContextIdentity = trustContextIdentity
        this.clientIdentity = clientIdentity
        this.providerIdentity = providerIdentity
        this.securityContext = securityContext
        this.contextVersion = contextVersion
    }

    /* Internal comparison; keeps the type free of a public equality contract. */
    func sameAs(other: TlsSessionKey): Bool {
        serverIdentity == other.serverIdentity && alpnContext == other.alpnContext &&
            trustContextIdentity == other.trustContextIdentity &&
            clientIdentity == other.clientIdentity && providerIdentity == other.providerIdentity &&
            securityContext == other.securityContext && contextVersion == other.contextVersion
    }
}

/* Secret-free diagnostics for one cache. */
public struct TlsSessionCacheSnapshot {
    public let entries: Int64
    public let encodedBytes: Int64

    public init(entries: Int64, encodedBytes: Int64) {
        this.entries = entries
        this.encodedBytes = encodedBytes
    }
}

private class TlsSessionEntry {
    let key: TlsSessionKey
    let expiresAt: MonotonicInstant
    let singleUse: Bool
    var encoded: Array<Byte>
    var consumed = false

    init(key: TlsSessionKey, expiresAt: MonotonicInstant, singleUse: Bool, encoded: Array<Byte>) {
        this.key = key
        this.expiresAt = expiresAt
        this.singleUse = singleUse
        this.encoded = encoded
    }

    func expired(now: MonotonicInstant): Bool { now >= expiresAt }

    func take(): ?Array<Byte> {
        if (singleUse) {
            if (consumed) { return None }
            consumed = true
        }
        /* The caller receives an owned copy; the stored bytes stay zeroizable. */
        Some<Array<Byte>>(encoded.clone())
    }

    func clear(): Unit {
        for (index in 0..encoded.size) { encoded[index] = 0 }
        encoded = Array<Byte>()
    }
}

/*
 * A bounded LRU cache of encoded TLS sessions. Limits are hard: a new entry
 * that would exceed a ceiling evicts least-recently-used entries or is refused,
 * never silently enlarged.
 */
public class TlsSessionCache <: Resource {
    public static let DefaultMaximumEntries: Int64 = 256
    public static let DefaultMaximumBytes: Int64 = 4 * 1024 * 1024
    public static let DefaultMaximumSessionBytes: Int64 = 256 * 1024

    private let gate = Monitor()
    public let clock: Clock
    private let maximumEntries: Int64
    private let maximumBytes: Int64
    private let maximumSessionBytes: Int64
    private var entries = ArrayList<TlsSessionEntry>()
    private var encodedBytes: Int64 = 0
    private var closed = false

    public init(maximumEntries!: Int64 = DefaultMaximumEntries,
        maximumEncodedBytes!: Int64 = DefaultMaximumBytes,
        maximumOneSessionBytes!: Int64 = DefaultMaximumSessionBytes, clock!: Clock = SystemClock()) {
        if (maximumEntries <= 0 || maximumEntries > 4096 || maximumEncodedBytes <= 0 ||
            maximumEncodedBytes > 64 * 1024 * 1024 || maximumOneSessionBytes <= 0 ||
            maximumOneSessionBytes > 1024 * 1024 || maximumOneSessionBytes > maximumEncodedBytes) {
            throw IllegalArgumentException("TLS session cache limits are invalid")
        }
        this.maximumEntries = maximumEntries
        this.maximumBytes = maximumEncodedBytes
        this.maximumSessionBytes = maximumOneSessionBytes
        this.clock = clock
    }

    /* Stores one encoded session; false when the ceiling refuses it. */
    public func put(key: TlsSessionKey, encoded: Array<Byte>, lifetimeSeconds: UInt64,
        singleUse!: Bool = false): Bool {
        if (lifetimeSeconds == 0u64 || lifetimeSeconds > UInt64(Int64.Max / 1000000000)) { return false }
        putUntil(key, encoded, clock.now() + Duration.second * Int64(lifetimeSeconds), singleUse: singleUse)
    }

    /** Deadline relative to the issuing engine's clock, not the time the application finished its read. */
    public func putUntil(key: TlsSessionKey, encoded: Array<Byte>, expiresAt: MonotonicInstant,
        singleUse!: Bool = false): Bool {
        synchronized(gate) {
            if (closed) { throw TlsException(TlsErrorCode.Closed, "the TLS session cache is closed") }
            if (encoded.isEmpty() || encoded.size > maximumSessionBytes) { return false }
            let now = clock.now()
            if (expiresAt <= now) { return false }
            prune(now)
            var expiry = expiresAt
            for (index in 0..entries.size) {
                if (entries[index].key.sameAs(key)) {
                    let previous = entries[index]
                    if (previous.encoded == encoded && previous.expiresAt < expiry) { expiry = previous.expiresAt }
                    encodedBytes -= entries[index].encoded.size
                    entries[index].clear()
                    entries.remove(at: index)
                    break
                }
            }
            while (entries.size > 0 &&
                (entries.size >= maximumEntries || encodedBytes + encoded.size > maximumBytes)) {
                let victim = entries[0]
                encodedBytes -= victim.encoded.size
                victim.clear()
                entries.remove(at: 0)
            }
            entries.add(TlsSessionEntry(key, expiry, singleUse, encoded.clone()))
            encodedBytes += encoded.size
            true
        }
    }

    /* Takes a usable ticket for this partition, if any; single-use entries are spent. */
    public func take(key: TlsSessionKey): ?Array<Byte> {
        synchronized(gate) {
            if (closed) { throw TlsException(TlsErrorCode.Closed, "the TLS session cache is closed") }
            prune(clock.now())
            for (index in 0..entries.size) {
                let entry = entries[index]
                if (!entry.key.sameAs(key)) { continue }
                let value = entry.take()
                if (entry.singleUse || value.isNone()) {
                    encodedBytes -= entry.encoded.size
                    entry.clear()
                    entries.remove(at: index)
                } else {
                    /* Recency: a hit moves the entry to the young end. */
                    entries.remove(at: index)
                    entries.add(entry)
                }
                return value
            }
            None
        }
    }

    public func snapshot(): TlsSessionCacheSnapshot {
        synchronized(gate) {
            if (!closed) { prune(clock.now()) }
            TlsSessionCacheSnapshot(entries.size, encodedBytes)
        }
    }

    public func close(): Unit {
        synchronized(gate) {
            for (entry in entries) { entry.clear() }
            entries = ArrayList<TlsSessionEntry>()
            encodedBytes = 0
            closed = true
        }
    }

    public func isClosed(): Bool { synchronized(gate) { closed } }

    /* Expired entries never occupy a slot. */
    private func prune(now: MonotonicInstant): Unit {
        var index = entries.size
        while (index > 0) {
            index--
            if (entries[index].expired(now)) {
                let victim = entries[index]
                encodedBytes -= victim.encoded.size
                victim.clear()
                entries.remove(at: index)
            }
        }
    }
}

/* ---- SNI routing ---- */

/* Why an SNI table or selection was refused. */
@Derive[Equatable, ToString]
public enum TlsServerNameErrorCode {
    | EmptyRoutes
    | TooManyRoutes
    | MixedProviders
    | DuplicateServerName
    | MissingServerName
    | NoMatchingServerName
}

public class TlsServerNameException <: Exception {
    public let code: TlsServerNameErrorCode
    public let serverName: ?String

    public init(code: TlsServerNameErrorCode, message: String, serverName!: ?String = None) {
        super(message)
        this.code = code
        this.serverName = serverName
    }

    protected override func getClassName(): String { "TlsServerNameException" }
}

/* One exact canonical server name mapped to one immutable context. */
public class TlsServerNameRoute {
    public let serverName: String
    public let context: TlsServerContext

    public init(serverName: String, context: TlsServerContext) {
        this.serverName = canonicalServerName(serverName)
        this.context = context
    }
}

/*
 * Immutable exact-match SNI table. Once routing is enabled an absent or unknown
 * name is refused; there is no fallback certificate.
 */
public class TlsServerContextSelector {
    private let routes: Array<TlsServerNameRoute>
    public let manifest: TlsProviderManifest

    public init(routes: Array<TlsServerNameRoute>) {
        if (routes.isEmpty()) {
            throw TlsServerNameException(TlsServerNameErrorCode.EmptyRoutes,
                "a TLS SNI table requires at least one route")
        }
        if (routes.size > 256) {
            throw TlsServerNameException(TlsServerNameErrorCode.TooManyRoutes,
                "a TLS SNI table supports at most 256 routes")
        }
        let snapshot = routes.clone()
        let owner = snapshot[0].context.capabilities.manifest
        for (index in 0..snapshot.size) {
            if (!owner.sameProviderInstance(snapshot[index].context.capabilities.manifest)) {
                throw TlsServerNameException(TlsServerNameErrorCode.MixedProviders, "TLS SNI routes must share one provider")
            }
            for (prior in 0..index) {
                if (snapshot[prior].serverName == snapshot[index].serverName) {
                    throw TlsServerNameException(TlsServerNameErrorCode.DuplicateServerName,
                        "TLS SNI route names must not repeat",
                        serverName: Some(snapshot[index].serverName))
                }
            }
        }
        this.routes = snapshot
        this.manifest = owner
    }

    /* Exact canonical match; never a suffix or wildcard match. */
    public func select(serverName: ?String): TlsServerContext {
        let requested = match (serverName) {
            case Some(value) => value
            case None => throw TlsServerNameException(TlsServerNameErrorCode.MissingServerName,
                "TLS SNI routing is enabled but the client sent no server name")
        }
        let canonical = canonicalServerName(requested)
        for (route in routes) {
            if (route.serverName == canonical) { return route.context }
        }
        throw TlsServerNameException(TlsServerNameErrorCode.NoMatchingServerName,
            "no TLS context matches the requested server name", serverName: Some(canonical))
    }
}

private func canonicalServerName(value: String): String {
    try {
        return TlsReferenceIdentity.Dns(value).text
    } catch (_: TlsIdentityException) {
        throw TlsServerNameException(TlsServerNameErrorCode.NoMatchingServerName,
            "a TLS server name must be a canonical ASCII host name")
    }
}

/* ---- caller-selected system trust ---- */

/* Where a platform trust snapshot came from; part of the trust identity. */
@Derive[Equatable, ToString]
public enum TlsSystemTrustKind {
    /* One PEM bundle file. */
    | CaBundle
    /* One hashed certificate directory. */
    | HashedDirectory
}

/* Bounded, immutable bytes for a single PEM input. A hash is present only for
 * a numbered directory member, whose decoded subject/issuer the provider must verify. */
public class TlsTrustPem {
    public let expectedHash: ?UInt32
    public let isCrl: Bool
    private let bytes: Array<Byte>

    internal init(bytes: Array<Byte>, hash: ?UInt32, crl: Bool) {
        this.bytes = bytes
        expectedHash = hash
        isCrl = crl
    }

    public func pemBytes(): Array<Byte> { bytes.clone() }
}

private const TrustMaxBytes: Int64 = 16 * 1024 * 1024
private const TrustMaxEntries: Int64 = 16384
private const TrustMaxInputs: Int64 = 4096

/* Capture from a caller-controlled, stable file or directory; the caller must
 * not change its entries during capture. Afterwards no path is reopened. */
public class TlsSystemTrustSource {
    public let kind: TlsSystemTrustKind
    public let path: String
    public let sourceIdentity: String

    private let inputs: Array<TlsTrustPem>

    private init(kind: TlsSystemTrustKind, path: String, inputs: Array<TlsTrustPem>) {
        this.kind = kind
        this.path = path
        this.inputs = inputs
        sourceIdentity = "system-capture:${allocateTlsContextVersion()}"
    }

    public func pemInputs(): Array<TlsTrustPem> { inputs.clone() }

    /* Requires one readable non-empty regular PEM bundle. */
    public static func caBundle(path: String): TlsSystemTrustSource {
        validateAbsolute(path, "CA bundle")
        TlsSystemTrustSource(TlsSystemTrustKind.CaBundle, path,
            [TlsTrustPem(readTrustPem(path, TrustMaxBytes), None, false)])
    }

    /* Requires one readable hashed certificate directory. */
    public static func hashedDirectory(path: String): TlsSystemTrustSource {
        validateAbsolute(path, "hashed certificate directory")
        let info = fileInfo(path, "hashed certificate directory")
        if (!info.isDirectory() || !info.canRead()) {
            throw TlsContextException(TlsContextErrorCode.MissingTrust,
                "the hashed certificate directory must be readable")
        }
        let capture = TrustDirectoryCapture()
        try { Directory.walk(path, { entry => capture.visit(path, entry.name); true }) }
        catch (_: FSException) { throw missingTrust("cannot capture CA directory") }
        if (capture.parts.isEmpty()) { throw missingTrust("CA directory has no indexed PEM material") }
        TlsSystemTrustSource(TlsSystemTrustKind.HashedDirectory, path, capture.parts.toArray())
    }

    /*
     * The caller's explicit environment selection: `SSL_CERT_FILE` or
     * `SSL_CERT_DIR`. An unset variable yields `None`; this never falls back to a
     * guessed default path.
     */
    public static func fromEnvironment(): ?TlsSystemTrustSource {
        if (let Some(file) <- nonEmptyVariable("SSL_CERT_FILE")) {
            return Some(caBundle(file))
        }
        if (let Some(directory) <- nonEmptyVariable("SSL_CERT_DIR")) {
            return Some(hashedDirectory(directory))
        }
        None
    }

}

private class TrustDirectoryCapture {
    let parts = ArrayList<TlsTrustPem>()
    private var total: Int64 = 0
    private var visited: Int64 = 0

    func visit(path: String, name: String): Unit {
        visited++
        if (visited > TrustMaxEntries) { throw missingTrust("CA directory scan limit exceeded") }
        let crl = name.endsWith(".r0")
        if (!((crl && name.size == 11) || (name.endsWith(".0") && name.size == 10))) { return }
        if (let Some(hash) <- trustNameHash(name)) {
            let prefix = path + "/" + name[0..(name.size - 1)]
            var suffix: Int64 = 0
            while (suffix == 0 || exists(prefix + suffix.toString())) {
                if (parts.size == TrustMaxInputs) { throw missingTrust("CA input limit exceeded") }
                let bytes = readTrustPem(prefix + suffix.toString(), TrustMaxBytes - total)
                parts.add(TlsTrustPem(bytes, Some(hash), crl))
                total += bytes.size
                suffix++
            }
        }
    }
}

private func missingTrust(reason: String): TlsContextException {
    TlsContextException(TlsContextErrorCode.MissingTrust, reason)
}

private func trustNameHash(name: String): ?UInt32 {
    var hash: UInt32 = 0
    for (index in 0..8) {
        let ch = name[index]
        let nibble = if (ch >= b'0' && ch <= b'9') { ch - b'0' }
            else if (ch >= b'a' && ch <= b'f') { ch - b'a' + 10 }
            else { return None }
        hash = (hash << 4) | UInt32(nibble)
    }
    Some(hash)
}

private func readTrustPem(path: String, remaining: Int64): Array<Byte> {
    /*
     * Follow ordinary CA symlinks once, then capture only that target: all later
     * checks and imports use the captured bytes, never the path again. An empty
     * input is refused here rather than reported as a size shortfall.
     */
    let target = try {
        canonicalize(path)
    } catch (_: FSException) {
        throw missingTrust("cannot read CA input")
    }
    match (captureRegularFile(target, 1, remaining)) {
        case RegularFileCapture.Captured(bytes) => bytes
        case RegularFileCapture.TooSmall | RegularFileCapture.NotRegular | RegularFileCapture.TooLarge =>
            throw missingTrust("CA input must be a bounded non-empty regular file")
        case RegularFileCapture.Truncated =>
            throw missingTrust("CA input was truncated during capture")
        case RegularFileCapture.Grew => throw missingTrust("CA input grew during capture")
        case RegularFileCapture.Unreadable => throw missingTrust("cannot read CA input")
    }
}

private func validateAbsolute(path: String, what: String): Unit {
    if (path.isEmpty() || path.contains("\u{0}") || !path.startsWith("/")) {
        throw TlsContextException(TlsContextErrorCode.MissingTrust,
            "the ${what} path must be absolute and non-empty")
    }
}

private func fileInfo(path: String, what: String): FileInfo {
    try {
        FileInfo(path)
    } catch (_: FSException) {
        throw TlsContextException(TlsContextErrorCode.MissingTrust,
            "the ${what} cannot be inspected")
    }
}
