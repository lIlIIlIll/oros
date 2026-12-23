/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/http1/tls_server_test.cj and src/internal/tls_engine/{engine_pump,provider}_test.cj.
 * Inspect the actual sessions before lending them to the HTTP codecs. */
package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1ConnectionOwnership, Http1MessageBody, Http1Release, Http1ServerConnection,
    Http1ServerResponse, HttpClientConnection, HttpDuplex, HttpHeaders, HttpMethod, HttpOrigin}
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
import oros.testing.MemoryDuplex
import oros.time.Clock
import oros.tls.{TlsClientContext, TlsClosureEvidence, TlsContextErrorCode, TlsContextException, TlsErrorCode,
    TlsException, TlsHandshakeStep, TlsPeerEvidence, TlsProvider, TlsReferenceIdentity, TlsServerContext,
    TlsSession, TlsVersion}
import oros.tls as tls
import oros_awslc.openAwsLcProvider
import std.env.getVariable
import std.unittest.*
import std.unittest.testmacro.*

private class PlaintextWire <: DirectReader & DirectWriter & DirectResource {
    PlaintextWire(private let session: TlsSession) {}
    public prop clock: Clock { get() { session.clock } }
    public func read(target: Array<Byte>, options!: IOOptions): Int64 { session.read(target, options: options) }
    public func write(bytes: ByteView, options!: IOOptions): Int64 { session.write(bytes, options: options) }
    public func close(options!: IOOptions): Unit { session.close(options: options) }
    public func abort(): Unit { session.abort() }
    public func isClosed(): Bool { session.isClosed() }
    func wire(): HttpDuplex { HttpDuplex(this, this, this) }
}

private func settingForExchange(key: String): String {
    getVariable(key) ?? throw IllegalStateException("Missing exchange input ${key}")
}

private func verifyExchangePeer(session: TlsSession, server: Bool, mutual: Bool, der: Array<Byte>): Unit {
    let info = session.handshakeInfo().getOrThrow()
    @Expect(!info.resumed && info.negotiatedAlpn == Some("http/1.1"))
    @Expect(info.provider.providerId == "aws-lc" && !info.cipherSuite.isEmpty())
    match (session.peerEvidence()) {
        case Some(TlsPeerEvidence.NoPeerCertificate) => @Expect(server && !mutual)
        case Some(TlsPeerEvidence.Verified(peer)) =>
            @Expect(!server || mutual)
            @Assert(peer.size, 1)
            @Expect(peer[0].derBytes(), der)
            @Expect(peer.verifiedReferenceIdentity, if (server) { None<String> } else { Some("example.com") })
            @Expect(peer.matchedPinIndex, if (mutual) { None<Int64> } else { Some(0i64) })
        case _ => @Fail("No fresh TLS session evidence")
    }
}

private func authenticatedExchange(provider: TlsProvider, client: TlsSession, server: TlsSession,
    options: IOOptions): Unit {
    let incoming = Http1ServerConnection(PlaintextWire(server).wire(), ownership: Http1ConnectionOwnership.Borrowed)
    let origin = HttpOrigin.parse("https://example.com/secure")
    let outgoing = HttpClientConnection(origin, PlaintextWire(client).wire(), ownership: Http1ConnectionOwnership.Borrowed)
    // Closing admission must not invalidate either admitted engine.
    provider.close()
    @Expect(@AssertThrows[TlsException](provider.runtimeSnapshot()).tlsCode, TlsErrorCode.Closed)
    let serving = spawnScoped {
        let request = incoming.nextRequest(options: options).getOrThrow()
        @Assert(request.head.method.value == "GET" && request.head.target == "/secure")
        @Expect(request.head.headers.getFirst("host"), Some("example.com"))
        @Expect(request.body.read([0u8], options: options), 0)
        let headers = HttpHeaders.builder().add("X-Wirestack-TLS", "http1").build()
        let reply = Http1ServerResponse(200, reason: "OK", headers: headers, body: Some(Http1MessageBody.bytes(ByteView.empty)))
        @Expect(incoming.sendResponse(reply, options: options) == Http1Release.Reusable)
        incoming.close(options: options)
        server.close(options: options)
    }
    try {
        let response = outgoing.sendRequest(Http1ClientRequest(HttpMethod("GET")), options: options)
        @Expect(response.head.status, 200u16)
        @Expect(response.head.headers.getFirst("x-wirestack-tls"), Some("http1"))
        @Expect(response.head.headers.getFirst("content-length"), Some("0"))
        @Expect(response.read([0u8], options: options), 0)
        @Expect(response.release(options: options) == Http1Release.Reusable)
        outgoing.close(options: options)
        client.close(options: options)
    } finally {
        if (!client.isClosed()) { client.abort() }
        serving.await()
    }
    for (session in [client, server]) {
        @Expect(match (session.closureEvidence) { case Some(TlsClosureEvidence.CloseNotify) => true; case _ => false })
        @Expect(session.isClosed())
        session.close(options: options)
    }
}

private func exchangeSessions(provider: TlsProvider, context: TlsClientContext, endpoint: TlsServerContext,
    mutual: Bool, der: Array<Byte>): Unit {
    let (left, right) = MemoryDuplex.pair(capacity: 65536, maxChunk: 31)
    let options = IOOptions().withTimeout(5 * Duration.second, left.clock)
    let accepting = spawnScoped { TlsSession.accept(provider, endpoint, right, right, right, options: options) }
    let client = try {
        TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.com"), left, left, left,
            serverName: Some("example.com"), peerPort: Some(443), options: options)
    } catch (failure: Exception) {
        retireServerAfterClientFailure(accepting.await)
        throw failure
    } catch (failure: Error) {
        retireServerAfterClientFailure(accepting.await)
        throw failure
    }
    try {
        let server = accepting.await()
        try {
            verifyExchangePeer(client, false, mutual, der)
            verifyExchangePeer(server, true, mutual, der)
            authenticatedExchange(provider, client, server, options)
        } finally { if (!server.isClosed()) { server.abort() } }
    } finally { if (!client.isClosed()) { client.abort() } }
}

private func retireServerAfterClientFailure(join: () -> TlsSession): Unit {
    let server = try { join() } catch (_: IOException) { return }
    server.abort()
}

@Test
func requiredAuthenticationRejectsAnonymousClientBeforeHttp(): Unit {
    let directory = settingForExchange("OROS_TLS_TEST_MATERIAL")
    let cert = directory + "/leaf.der"
    let provider = openAwsLcProvider()
    try {
        let server = serverContext(provider, cert, cert, directory + "/leaf.pk8", ["http/1.1"])
        try {
            let anonymous = TlsClientContext.builder(provider.capabilities()).trust(trustPolicy(cert, "der", None))
                .versions(TlsVersion.Tls13, TlsVersion.Tls13).alpn(["http/1.1"]).build()
            spawnScoped {
                let (left, right) = MemoryDuplex.pair(capacity: 65536)
                let options = IOOptions().withTimeout(5 * Duration.second, left.clock)
                let accepting = spawnScoped {
                    @AssertThrows[TlsException](TlsSession.accept(provider, server, right, right, right,
                        options: options).abort())
                }
                try {
                    let session = TlsSession.connect(provider, anonymous, TlsReferenceIdentity.dns("example.com"),
                        left, left, left, options: options)
                    try {
                        let error = accepting.await()
                        @Expect(error.tlsCode == TlsErrorCode.ClientCertificateRequired)
                        @Expect(error.kind == IOErrorKind.InvalidData && error.transferred == 0)
                    } finally { session.abort() }
                } finally { accepting.await() }
            }.await()
        } finally { server.identity.privateKey.close() }
    } finally { provider.close() }
}

private func exchangeContexts(mutual: Bool): Unit {
    let directory = settingForExchange("OROS_TLS_TEST_MATERIAL")
    let cert = directory + "/leaf.der"
    let provider = openAwsLcProvider()
    try {
        let auth = if (mutual) { tls.ClientAuthentication.Required } else { tls.ClientAuthentication.Optional }
        let server = serverContext(provider, cert, cert, directory + "/leaf.pk8", ["http/1.1"], authentication: auth)
        try {
            let trust = if (mutual) { trustPolicy(cert, "der", None) }
                else { trustPolicy(directory + "/leaf.spki.sha256", "pin", None) }
            let builder = TlsClientContext.builder(provider.capabilities()).trust(trust).alpn(["http/1.1"])
            if (mutual) { builder.identity(server.identity) }
            let context = builder.build()
            try {
                let der = materialBytes(cert)
                spawnScoped { exchangeSessions(provider, context, server, mutual, der) }.await()
            } finally { if (let Some(identity) <- context.identity) { identity.privateKey.close() } }
        } finally { server.identity.privateKey.close() }
    } finally { provider.close() }
}

@Test
func requiredClientCertificateCarriesAnAuthenticatedHttpExchange(): Unit { exchangeContexts(true) }

@Test
func optionalAnonymousPeerAndPinnedServerCarryAnHttpExchange(): Unit { exchangeContexts(false) }

@Test
func explicitSystemBundleIsLoadedWithoutFallingBackOnMissingInput(): Unit {
    let path = settingForExchange("OROS_SYSTEM_BUNDLE")
    let trust = trustPolicy(path, "bundle", None)
    let source = trust.systemSource().getOrThrow()
    @Expect(source.path == path && source.pemInputs().size == 1)
    let provider = openAwsLcProvider()
    try {
        let context = clientContext(provider, trust, ["http/1.1"])
        let engine = provider.createClientEngine(context, TlsReferenceIdentity.dns("example.com"),
            serverName: None<String>, peerPort: None<UInt16>)
        try {
            @Expect(match (engine.handshakeStep()) { case TlsHandshakeStep.WantRead => true; case _ => false })
            @Expect(engine.pendingCiphertext() > 0)
        } finally { engine.close() }
        let missing = settingForExchange("OROS_TLS_TEST_MATERIAL") + "/not-present.pem"
        let failure = @AssertThrows[TlsContextException](trustPolicy(missing, "bundle", None))
        @Expect(failure.code, TlsContextErrorCode.MissingTrust)
    } finally { provider.close() }
}
