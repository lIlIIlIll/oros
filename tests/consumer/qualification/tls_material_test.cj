/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/tls_engine/{engine_pump,identity,provider}_test.cj. The external
 * material generator supplies a fresh self-signed leaf for each run. */
package oros_https_loopback_example

import oros.tls.{TlsErrorCode, TlsException, TlsHandshakeStep, TlsReferenceIdentity}
import oros_awslc.openAwsLcProvider
import std.env.getVariable
import std.unittest.*
import std.unittest.testmacro.*

private func materialDirectory(): String {
    getVariable("OROS_TLS_TEST_MATERIAL") ?? throw IllegalStateException("Missing fixture directory")
}

private func containsName(bytes: Array<Byte>, text: String): Bool {
    let name = text.toArray()
    for (start in 0..(bytes.size - name.size + 1)) {
        if (bytes[start..start + name.size] == name) { return true }
    }
    false
}

@Test
func explicitTrustBundleDoesNotPutTheReferenceNameInClientHello(): Unit {
    let provider = openAwsLcProvider()
    try {
        let bundle = materialDirectory() + "/leaf.pem"
        let trust = trustPolicy(bundle, "bundle", None)
        @Expect(trust.systemSource().getOrThrow().path, bundle)
        let context = clientContext(provider, trust, ["http/1.1"])
        let reference = TlsReferenceIdentity.dns("verify.example")
        let engine = provider.createClientEngine(context, reference, serverName: Some("sni.example"), peerPort: None)
        try {
            @Expect(match (engine.handshakeStep()) { case TlsHandshakeStep.WantRead => true; case _ => false })
            let pending = engine.pendingCiphertext()
            @Assert(pending > 5 && pending <= 4096)
            let hello = Array<Byte>(pending, repeat: 0)
            @Assert(engine.drainCiphertext(hello), pending)
            @Expect(hello[0] == 22 && hello[5] == 1)
            @Expect(containsName(hello, "sni.example"))
            @Expect(!containsName(hello, "verify.example"))
        } finally { engine.close() }
    } finally { provider.close() }
}

@Test
func providerRejectsTrailingPkcs8AndAcceptsTheOriginalRegularFile(): Unit {
    let directory = materialDirectory()
    let provider = openAwsLcProvider()
    try {
        let leaf = directory + "/leaf.der"
        let load = { name: String => serverContext(provider, leaf, leaf, directory + name, ["http/1.1"]) }
        let _ = @AssertThrows[IllegalArgumentException](load("/oversize"))
        let _ = @AssertThrows[IllegalArgumentException](load("/"))
        let malformed = load("/trailing.pk8")
        try {
            let failure = @AssertThrows[TlsException](provider.createServerEngine(malformed).close())
            @Expect(failure.tlsCode, TlsErrorCode.ProviderFailure)
        } finally { malformed.identity.privateKey.close() }
        let first = load("/leaf.pk8")
        try {
            @Expect(!first.identity.privateKey.isClosed())
            let second = load("/leaf.pk8")
            try {
                @Expect(first.identity.contextIdentity, second.identity.contextIdentity)
                @Expect(first.contextVersion != second.contextVersion)
                provider.createServerEngine(first).close()
            } finally { second.identity.privateKey.close() }
        } finally { first.identity.privateKey.close() }
        @Expect(first.identity.privateKey.isClosed())
    } finally { provider.close() }
}
