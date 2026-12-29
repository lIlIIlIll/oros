/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/platform/linux/system_trust_test.cj and src/internal/tls_engine/context_test.cj.
 * The application selects the source. No default store participates in these tests. */
package oros.tls

import std.env.getTempDirectory
import std.fs.{Directory, File, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
func missingTrustInputsNeverSelectAnImplicitProviderStore(): Unit {
    let base = Directory.createTemp(getTempDirectory()).toString()
    try {
        let bundle = @AssertThrows[TlsContextException](TlsSystemTrustSource.caBundle(base + "/absent.pem"))
        let directory = @AssertThrows[TlsContextException](TlsSystemTrustSource.hashedDirectory(base + "/absent"))
        @Expect(bundle.code, TlsContextErrorCode.MissingTrust)
        @Expect(directory.code, TlsContextErrorCode.MissingTrust)
        @Expect(TlsTrustPolicy.system().systemSource().isNone())
    } finally { removeIfExists(base, recursive: true) }
}

@Test
func hashedDirectoryNeedsAReadableIndexZeroEntry(): Unit {
    let path = Directory.createTemp(getTempDirectory()).toString()
    try {
        for (name in ["README", "not-a-hash.0", "0123abcd.1"]) {
            File.writeTo(path + "/" + name, [2u8])
            let error = @AssertThrows[TlsContextException](TlsSystemTrustSource.hashedDirectory(path))
            @Expect(error.code, TlsContextErrorCode.MissingTrust)
        }
        File.writeTo(path + "/0123abcd.0", [1u8])
        let selected = TlsSystemTrustSource.hashedDirectory(path)
        @Expect(selected.path, path)
        @Expect(match (selected.kind) { case HashedDirectory => true; case _ => false })
        let inputs = selected.pemInputs()
        @Assert(inputs.size, 2)
        @Expect(inputs[0].expectedHash, Some(0x0123abcdu32))
        @Expect(inputs[0].pemBytes(), [1u8])
        @Expect(inputs[1].pemBytes(), [2u8])
    } finally { removeIfExists(path, recursive: true) }
}

@Test
func providerBitsCannotSupplyPlatformAdapters(): Unit {
    let manifest = TlsProviderManifest("linux", "1", "test", "linux", "0", UInt64.Max)
    let bare = TlsCapabilities.fromManifest(manifest)
    let installed = TlsCapabilities.fromManifest(manifest, systemTrustAvailable: true)
    for (feature in [TlsCapability.CustomRoots, TlsCapability.ClientCertificate, TlsCapability.ServerMode,
        TlsCapability.Tls12, TlsCapability.Tls13, TlsCapability.Http2]) {
        @Expect(bare.supports(feature) && installed.supports(feature))
    }
    @Expect(!bare.supports(TlsCapability.SystemTrust) && installed.supports(TlsCapability.SystemTrust))
    for (feature in [TlsCapability.HardwareKeys, TlsCapability.NetworkBinding]) {
        @Expect(!bare.supports(feature) && !installed.supports(feature))
    }
}

@Test
func builderRefusesBareSystemTrustWithoutCallerSnapshot(): Unit {
    let manifest = TlsProviderManifest("linux", "1", "test", "linux", "0", UInt64.Max)
    let withoutSystem = TlsCapabilities.fromManifest(manifest)
    let withSystem = TlsCapabilities.fromManifest(manifest, systemTrustAvailable: true)

    let missingCap = @AssertThrows[TlsContextException](TlsClientContext.builder(withoutSystem).build())
    @Expect(missingCap.code, TlsContextErrorCode.UnsupportedCapability)

    let defaultBare = @AssertThrows[TlsContextException](TlsClientContext.builder(withSystem).build())
    @Expect(defaultBare.code, TlsContextErrorCode.MissingTrust)

    let explicitBare = @AssertThrows[TlsContextException](
        TlsClientContext.builder(withSystem).trust(TlsTrustPolicy.system()).build())
    @Expect(explicitBare.code, TlsContextErrorCode.MissingTrust)

    let identity = TlsLocalIdentity(TlsCertificateChain([TlsCertificate([0x30u8])]), TlsPrivateKey.pkcs8([0x01u8]))
    try {
        let serverBare = @AssertThrows[TlsContextException](
            TlsServerContext.builder(withSystem).identity(identity)
                .clientAuthentication(ClientAuthentication.Required)
                .clientTrust(TlsTrustPolicy.system()).build())
        @Expect(serverBare.code, TlsContextErrorCode.MissingTrust)
    } finally { identity.privateKey.close() }

    let base = Directory.createTemp(getTempDirectory()).toString()
    try {
        let bundle = base + "/ca.pem"
        File.writeTo(bundle, [0x41u8])
        let source = TlsSystemTrustSource.caBundle(bundle)
        let built = TlsClientContext.builder(withSystem)
            .trust(TlsTrustPolicy.systemSnapshot(source)).build()
        @Expect(built.trust.systemSource().isSome())
    } finally { removeIfExists(base, recursive: true) }
}
