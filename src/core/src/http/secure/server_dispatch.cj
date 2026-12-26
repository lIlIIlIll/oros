package oros.http.secure

import oros.http.{Http1ConnectionOwnership, Http1ServerConnection, Http2Connection, Http2ServerConfiguration,
    HttpDuplex, HttpServerGeneration, HttpServerGenerationState}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkBudget, NetworkStage, NetworkTimeoutPolicy}
import oros.tls.{TlsConnectRetirement, TlsErrorCode, TlsException, TlsProvider, TlsServerContext, TlsSession}

/** A single authenticated server connection. The HTTP/2 variant is unstarted. */
public enum HttpTlsServerConnection {
    | Http11(Http1ServerConnection)
    | Http2(Http2Connection)
}

/** Takes the accepted duplex on entry, including invalid configuration and handshake failure.
 * Returns an unstarted server connection. Client certificate policy belongs to context. */
public func acceptHttp2Tls(provider: TlsProvider, context: TlsServerContext, wire: HttpDuplex,
    options!: IOOptions = IOOptions(), timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(),
    configuration!: Http2ServerConfiguration = Http2ServerConfiguration()): Http2Connection {
    let (_, stage) = serverHandshakeBudget(context, wire, options, timeouts, strictH2: true)
    let session = TlsSession.accept(provider, context, wire.reader, wire.writer, wire.resource, options: stage)
    try {
        let protocol = verifiedHandshake(session, None).negotiatedAlpn
        if (protocol != Some("h2")) { throw TlsException(TlsErrorCode.NoSharedAlpn, "TLS peer did not negotiate h2") }
        stage.checkActive(session.clock)
        options.checkActive(session.clock)
        Http2Connection.server(secureDuplex(session), configuration: configuration)
    } catch (failure: Exception) { discardSession(session); throw failure }
      catch (failure: Error) { discardSession(session); throw failure }
}

/** Takes one accepted wire and dispatches one attested handshake. ALPN may
 * advertise h2, http/1.1, or both. An empty server ALPN list explicitly
 * selects legacy HTTP/1.1. Alerts and failed selections never fall back. */
public func acceptHttpTls(provider: TlsProvider, context: TlsServerContext, wire: HttpDuplex,
    options!: IOOptions = IOOptions(), timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(),
    configuration!: Http2ServerConfiguration = Http2ServerConfiguration()): HttpTlsServerConnection {
    let (offered, stage) = serverHandshakeBudget(context, wire, options, timeouts, strictH2: false)
    let session = TlsSession.accept(provider, context, wire.reader, wire.writer, wire.resource, options: stage)
    dispatchServer(session, offered, stage, configuration)
}

struct HttpServerTlsAttempt {
    let generation: HttpServerGeneration
    let receipt: TlsConnectRetirement
    init(generation: HttpServerGeneration, receipt: TlsConnectRetirement) {
        this.generation = generation
        this.receipt = receipt
    }
}

func prepareHttpServerContext(provider: TlsProvider, context: TlsServerContext): TlsServerContext {
    validateServerProtocols(context.alpnProtocols())
    context.prepareReplacement(provider)
}

func requireServerGeneration(permit: HttpServerGeneration): Unit {
    if (permit.state() == HttpServerGenerationState.Revoked) { throw IOException(IOErrorKind.Closed, 0) }
}

func acceptManagedHttpTls(provider: TlsProvider, context: TlsServerContext, wire: HttpDuplex, options: IOOptions,
    configuration: Http2ServerConfiguration, attempt: HttpServerTlsAttempt): HttpTlsServerConnection {
    let offered = context.alpnProtocols()
    let session = TlsSession.accept(provider, context, wire.reader, wire.writer, wire.resource, options: options,
        retirement: Some(attempt.receipt))
    dispatchServer(session, offered, options, configuration, managed: Some(attempt))
}

private func dispatchServer(session: TlsSession, offered: Array<String>, options: IOOptions,
    configuration: Http2ServerConfiguration, managed!: ?HttpServerTlsAttempt = None): HttpTlsServerConnection {
    try {
        let negotiated = verifiedHandshake(session, None).negotiatedAlpn
        let permitted = if (let Some(protocol) <- negotiated) { offered.contains(protocol) } else { offered.isEmpty() }
        if (!permitted) { throw TlsException(TlsErrorCode.NoSharedAlpn, "TLS peer did not negotiate an enabled HTTP protocol") }
        options.checkActive(session.clock)
        let generation = managed.map { attempt => attempt.generation }
        if (let Some(permit) <- generation && permit.state() == HttpServerGenerationState.Revoked) {
            throw IOException(IOErrorKind.Closed, 0)
        }
        let secure = secureDuplex(session, retirement: managed.map { attempt => attempt.receipt })
        match (selectedHttpProtocol(negotiated)) {
            case HttpTlsProtocol.Http11 => HttpTlsServerConnection.Http11(Http1ServerConnection(secure,
                ownership: Http1ConnectionOwnership.Owned, generation: generation))
            case HttpTlsProtocol.Http2 => HttpTlsServerConnection.Http2(Http2Connection.server(secure,
                configuration: configuration, generation: generation))
        }
    } catch (failure: Exception) { discardSession(session); throw failure }
      catch (failure: Error) { discardSession(session); throw failure }
}

private func validateServerProtocols(offered: Array<String>): Unit {
    for (protocol in offered) {
        if (protocol != "h2" && protocol != "http/1.1") {
            throw IllegalArgumentException("TLS server advertises an unsupported HTTP protocol")
        }
    }
}

private func serverHandshakeBudget(context: TlsServerContext, wire: HttpDuplex, options: IOOptions,
    timeouts: NetworkTimeoutPolicy, strictH2!: Bool): (Array<String>, IOOptions) {
    try {
        let offered = context.alpnProtocols()
        if (strictH2 && (offered.size != 1 || offered[0] != "h2")) {
            throw IllegalArgumentException("HTTP/2 server requires ALPN h2")
        }
        validateServerProtocols(offered)
        let stage = NetworkBudget(wire.clock, options: options, policy: timeouts).forStage(NetworkStage.TlsHandshake).options
        stage.checkActive(wire.clock)
        (offered, stage)
    } catch (failure: Exception) { discard(wire.resource); throw failure }
      catch (failure: Error) { discard(wire.resource); throw failure }
}
