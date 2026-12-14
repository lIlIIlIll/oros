/* Adapted from Wirestack src/internal/tls_engine/package.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see THIRD_PARTY_NOTICES.md).
 * Provider-neutral execution and optional validation capabilities for Oros. */
package oros.tls

import oros.crypto.SecureRandom

/*
 * The execution SPI. An implementation owns exactly one provider instance,
 * translates provider-neutral values and never lets a provider handle escape.
 * `oros` itself never implements this and never imports an implementation.
 */
public interface TlsProvider <: SecureRandom {
    func manifest(): TlsProviderManifest
    func capabilities(): TlsCapabilities
    func runtimeSnapshot(): TlsRuntimeSnapshot
    func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String, peerPort!: ?UInt16): TlsEngine
    func createServerEngine(context: TlsServerContext): TlsEngine
    func fillSecureRandom(output: Array<Byte>): Unit

    /// Allocate only on explicit request. Empty requests still check provider lifetime.
    func randomBytes(size: Int64): Array<Byte> {
        if (size < 0) { throw IllegalArgumentException("Negative random byte count") }
        let output = Array<Byte>(size, repeat: 0u8)
        fillSecureRandom(output)
        output
    }
    func close(): Unit
}

/** Optional server factory. A routed engine starts without a default identity or trust roots. */
public interface TlsRoutedServerProvider {
    func createRoutedServerEngine(selector: TlsServerContextSelector): TlsEngine
}

/** Optional offline client-context validation. The provider must use its
 * production configuration checks and retire all temporary engines and
 * credential borrows before returning or throwing. It must not resolve, dial,
 * handshake, call external key services, or read or mutate session tickets. */
public interface TlsClientContextPreflight {
    func validateClientContext(context: TlsClientContext): Unit
}

/** Optional validation-only server facet. It must reuse the native
 * configuration checks without a handshake, private-key callback, or live
 * provider mutation (including ticket-key ages and caches). */
public interface TlsServerContextPreflight {
    func validateServerContext(context: TlsServerContext): Unit
}

/** External-credential providers validate the immutable leaf/key association
 * during identity construction, before opening a transport. This checks
 * public material, not proof of possession or trust in the certificate. */
public interface TlsExternalIdentityValidator {
    func validateExternalIdentity(leaf: TlsCertificate, key: TlsExternalKey): Unit
}
