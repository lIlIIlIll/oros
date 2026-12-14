package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http1MessageBody, Http1ServerConnection, Http1ServerResponse, Http2Connection, Http2ServerConfiguration,
    HttpDuplex}
import oros.http.secure.{HttpTlsServerConnection, acceptHttp2Tls, acceptHttpTls}
import oros.io.{IOOptions, readExactDirect, writeAllDirect}
import oros.tls.{ClientAuthentication, TlsCertificate, TlsCertificateChain, TlsException, TlsLocalIdentity,
    TlsPrivateKey, TlsProvider, TlsServerContext, TlsTrustPolicy, TlsVersion}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getStdOut
import std.fs.{File, FileInfo, OpenMode}
import std.net.IPSocketAddress

// The external peer creates regular files in a private per-run directory.
func materialBytes(path: String): Array<Byte> {
    let info = FileInfo(path)
    if (!info.isRegular() || info.size <= 0 || info.size > 262144) { throw IllegalArgumentException("bad TLS material") }
    let bytes = Array<Byte>(info.size, repeat: 0)
    let input = File(path, OpenMode.Read)
    try {
        var offset: Int64 = 0
        while (offset < bytes.size) {
            let n = input.read(bytes[offset..bytes.size])
            if (n == 0) { throw IllegalArgumentException("truncated TLS material") }
            offset += n
        }
        if (input.read(Array<Byte>(1, repeat: 0)) != 0) { throw IllegalArgumentException("TLS material grew") }
        bytes
    } finally { input.close() }
}

func serverContext(provider: TlsProvider, ca: String, cert: String, pkcs8: String,
    protocols: Array<String>, minimum!: TlsVersion = TlsVersion.Tls12,
    authentication!: ClientAuthentication = ClientAuthentication.Required): TlsServerContext {
    let raw = materialBytes(pkcs8)
    let key = try { TlsPrivateKey.pkcs8(raw) } finally { for (i in 0..raw.size) { raw[i] = 0 } }
    try {
        let identity = TlsLocalIdentity(TlsCertificateChain([TlsCertificate(materialBytes(cert))]), key)
        let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(materialBytes(ca))]))
        TlsServerContext.builder(provider.capabilities()).identity(identity).clientAuthentication(authentication)
            .clientTrust(trust).versions(minimum, TlsVersion.Tls13).alpn(protocols).build()
    } finally { key.close() }
}

enum MutualTlsMode { | Strict | InvalidMixed | ExtendedConnect | Negotiated | Http1Only | LegacyHttp1 }

func mutualTlsMode(argument: String): ?MutualTlsMode {
    match (argument) {
        case "--serve-mtls-h2" => Some(MutualTlsMode.Strict)
        case "--serve-mtls-mixed" => Some(MutualTlsMode.InvalidMixed)
        case "--serve-mtls-connect" => Some(MutualTlsMode.ExtendedConnect)
        case "--serve-mtls-selected" => Some(MutualTlsMode.Negotiated)
        case "--serve-mtls-h1" => Some(MutualTlsMode.Http1Only)
        case "--serve-mtls-legacy-h1" => Some(MutualTlsMode.LegacyHttp1)
        case _ => None<MutualTlsMode>
    }
}

func serveMutualTls(ca: String, cert: String, pkcs8: String, mode: MutualTlsMode): Int64 {
    let provider = openAwsLcProvider()
    try {
        let protocols = match (mode) {
            case MutualTlsMode.Negotiated => ["h2", "http/1.1"]
            case MutualTlsMode.InvalidMixed => ["http/1.1", "h2"]
            case MutualTlsMode.Http1Only => ["http/1.1"]
            case MutualTlsMode.LegacyHttp1 => Array<String>()
            case _ => ["h2"]
        }
        let context = serverContext(provider, ca, cert, pkcs8, protocols)
        try {
            spawnScoped {
                let streams = LinuxStreamEngine()
                try {
                    let net = LinuxNetworkEngine(streams: streams)
                    try {
                        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
                        try {
                            getStdOut().write("${listener.localAddress.port}\n".toArray())
                            let options = IOOptions(deadline: Some(net.clock.now() + 8 * Duration.second))
                            let tcp = listener.accept(options: options)
                            serveMutualWire(provider, context, HttpDuplex.of(tcp.views.direct), mode, options)
                        } finally { listener.close() }
                    } finally { net.shutdown() }
                } finally { streams.shutdown() }
            }.await()
        } finally { context.identity.privateKey.close() }
        0
    } catch (e: TlsException) {
        eprintln("REJECT TLS ${e.tlsCode}")
        3
    } catch (e: IllegalArgumentException) {
        if (let MutualTlsMode.InvalidMixed <- mode) {
            if (e.message != "HTTP/2 server requires ALPN h2") { throw e }
        } else { throw e }
        eprintln("REJECT CONFIG mixed ALPN")
        4
    } finally { provider.close() }
}

private func serveMutualWire(provider: TlsProvider, context: TlsServerContext, wire: HttpDuplex,
    mode: MutualTlsMode, options: IOOptions): Unit {
    let negotiate = match (mode) {
        case MutualTlsMode.Negotiated | MutualTlsMode.Http1Only | MutualTlsMode.LegacyHttp1 => true
        case _ => false
    }
    if (negotiate) {
        match (acceptHttpTls(provider, context, wire, options: options)) {
            case HttpTlsServerConnection.Http11(h1) => replyToAuthenticatedHttp1(h1, options)
            case HttpTlsServerConnection.Http2(h2) => serveH2(h2, options, false)
        }
        return
    }
    let extended = if (let MutualTlsMode.ExtendedConnect <- mode) { true } else { false }
    let h2 = acceptHttp2Tls(provider, context, wire, options: options,
        configuration: Http2ServerConfiguration(allowExtendedConnect: extended))
    serveH2(h2, options, extended)
}

private func replyToAuthenticatedHttp1(connection: Http1ServerConnection, options: IOOptions): Unit {
    try {
        let request = connection.nextRequest(options: options).getOrThrow()
        if (request.head.method.value != "GET" || request.head.target != "/mutual") {
            throw IllegalStateException("wrong authenticated request")
        }
        eprintln("ADMITTED h1 request")
        let _ = connection.sendResponse(Http1ServerResponse(200, reason: "OK",
            body: Some(Http1MessageBody.bytes(ByteView([0u8, 0xfdu8, 10u8])))), options: options)
    } finally { connection.close(options: options) }
}

private func serveH2(h2: Http2Connection, options: IOOptions, extended: Bool): Unit {
    try {
        h2.start(options: options)
        replyToAuthenticatedHttp2(h2, options, extended)
        h2.shutdown(options: options)
    } catch (e: Exception) { h2.abort(); throw e }
      catch (e: Error) { h2.abort(); throw e }
    finally { h2.finish(options: options) }
}

private func replyToAuthenticatedHttp2(h2: Http2Connection, options: IOOptions, extended: Bool): Unit {
    let stream = h2.acceptRequest(options: options)
    let head = stream.awaitRequest(options: options)
    if (extended) {
        if (head.scheme != "https" || head.method != "CONNECT" || head.path != "/mutual-tunnel" ||
            head.protocol != Some("example")) {
            throw IllegalStateException("wrong authenticated extended CONNECT")
        }
        h2.sendResponseHead(stream, 200, options: options)
        let data = Array<Byte>(2, repeat: 0)
        let input = stream.reader()
        readExactDirect(input, data, options: options)
        if (input.read(Array<Byte>(1, repeat: 0), options: options) != 0) {
            throw IllegalStateException("the TLS tunnel did not receive a half-close")
        }
        writeAllDirect(stream.output(), ByteView([data[1], data[0]]), options: options)
    } else {
        if (head.scheme != "https" || head.method != "GET" || head.path != "/mutual") {
            throw IllegalStateException("wrong authenticated request")
        }
        eprintln("ADMITTED h2 request")
        h2.sendResponseHead(stream, 200, options: options)
        writeAllDirect(stream.output(), ByteView([0u8, 0xfdu8, 10u8]), options: options)
    }
    stream.endLocalStream(options: options)
}
