/*
 * Runtime inventory copies for `TlsRuntimeSnapshot`.
 *
 * Adapted from Wirestack `src/tls/package_test.cj`
 * (`returnsDefensiveCopiesOfRuntimeInventories`) at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the provider is a scripted `TlsProvider`, because the
 * obligation is about the value Oros hands back, not about AWS-LC. The
 * snapshot's three inventories are `Array<String>` properties built from a
 * `clone`, so mutating what a caller received must not reach the stored value,
 * and a second read must return the stored value again.
 */

package oros.tls

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* A provider that reports one fixed runtime inventory and nothing else. */
@When[test]
private class InventoryProvider <: TlsProvider {
    private let manifestValue = TlsProviderManifest("inventory", "1", "inventory", "scripted", "0", 0x67fu64)
    private let snapshotValue: TlsRuntimeSnapshot

    init() {
        snapshotValue = TlsRuntimeSnapshot(manifestValue, "x86_64-unknown-linux-gnu", "fingerprint", false,
            "caller-supplied", ["1.2", "1.3"], ["1.1"], ["custom-roots", "server"])
    }

    public func manifest(): TlsProviderManifest { manifestValue }

    public func capabilities(): TlsCapabilities { TlsCapabilities.fromManifest(manifestValue) }

    public func runtimeSnapshot(): TlsRuntimeSnapshot { snapshotValue }

    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String = None, peerPort!: ?UInt16 = None): TlsEngine {
        throw IllegalStateException("this fixture creates no engine")
    }

    public func createServerEngine(context: TlsServerContext): TlsEngine {
        throw IllegalStateException("this fixture creates no engine")
    }

    public func fillSecureRandom(output: Array<Byte>): Unit { () }

    public func close(): Unit { () }
}

/*
 * Every inventory property hands out a copy: changing what the caller received
 * changes nothing for the next caller, and the stored value keeps its order.
 */
@When[test]
@Test
func runtimeInventoriesAreDefensiveCopies(): Unit {
    let provider = InventoryProvider()
    let snapshot = provider.runtimeSnapshot()
    @Expect(snapshot.supportedTlsVersions, ["1.2", "1.3"])
    @Expect(snapshot.httpVersions, ["1.1"])
    @Expect(snapshot.featureFlags, ["custom-roots", "server"])

    let versions = snapshot.supportedTlsVersions
    versions[0] = "tampered"
    let http = snapshot.httpVersions
    http[0] = "tampered"
    let flags = snapshot.featureFlags
    flags[0] = "tampered"

    @Expect(snapshot.supportedTlsVersions, ["1.2", "1.3"])
    @Expect(snapshot.httpVersions, ["1.1"])
    @Expect(snapshot.featureFlags, ["custom-roots", "server"])
    /* A later read still returns the stored value, not the caller's alias. */
    let again = snapshot.supportedTlsVersions
    again[1] = "tampered"
    @Expect(snapshot.supportedTlsVersions, ["1.2", "1.3"])
    @Expect(snapshot.targetTriple, "x86_64-unknown-linux-gnu")
    @Expect(snapshot.buildFingerprint, "fingerprint")
    @Expect(snapshot.externalOpenSslDependency, false)
    @Expect(snapshot.trustBackend, "caller-supplied")
    @Expect(refEq(snapshot.provider, provider.manifest()))
}
