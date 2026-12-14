package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.HttpDuplex
import oros.io.IOOptions
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsClientContext, TlsEngine, TlsErrorCode, TlsException,
    TlsIdentityException, TlsIdentityErrorCode, TlsReferenceIdentity, TlsRoutedServerProvider, TlsServerContextSelector,
    TlsServerNameException, TlsServerNameRoute, TlsSession, TlsTrustPolicy, TlsVersion}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.env.getStdOut
import std.net.IPSocketAddress

private func refused(code: TlsErrorCode, acquire: () -> TlsEngine): Unit {
    try { acquire().close() }
    catch (e: TlsException) { if (e.tlsCode != code) { throw e }; return }
    throw IllegalStateException("provider accepted a refused configuration")
}

func checkBinding(ca: String, cert: String, key: String): Int64 {
    let a = openAwsLcProvider(enableClientSessions: true)
    try {
        let b = openAwsLcProvider()
        try {
            let server = serverContext(a, ca, cert, key, ["a/1"])
            try {
                let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(materialBytes(ca))]))
                let client = TlsClientContext.builder(a.capabilities()).trust(trust).build()
                let table = TlsServerContextSelector([TlsServerNameRoute("peer.example.test", server)])
                let owner = (a as TlsRoutedServerProvider).getOrThrow()
                let other = (b as TlsRoutedServerProvider).getOrThrow()
                let reference = TlsReferenceIdentity.Dns("PEER.EXAMPLE.TEST.")
                let sni = Some("PEER.EXAMPLE.TEST.")
                let port = Some(443u16)
                a.createClientEngine(client, reference, serverName: sni, peerPort: port).close()
                a.createServerEngine(server).close(); owner.createRoutedServerEngine(table).close()
                rawRouteContract(a, client, table)
                for (badSni in [true, false]) {
                    let bad = "a..example.test"
                    try {
                        a.createClientEngine(client, if (badSni) { reference } else { TlsReferenceIdentity.Dns(bad) },
                            serverName: if (badSni) { Some(bad) } else { sni }, peerPort: port).close()
                    } catch (e: TlsIdentityException) { if (e.code != TlsIdentityErrorCode.InvalidReferenceDnsName) { throw e }; continue }
                    throw IllegalStateException("invalid TLS identity was accepted")
                }
                for (closed in [false, true]) {
                    if (closed) { b.close() }
                    let code = if (closed) { TlsErrorCode.Closed } else { TlsErrorCode.ProviderMismatch }
                    refused(code, { => b.createClientEngine(client, reference, serverName: sni, peerPort: port) })
                    refused(code, { => b.createServerEngine(server) })
                    refused(code, { => other.createRoutedServerEngine(table) })
                }
            } finally { server.identity.privateKey.close() }
        } finally { b.close() }
    } finally { a.close() }
    println("PASS binding")
    0
}

func serveRoutes(args: Array<String>): Int64 {
    let provider = openAwsLcProvider()
    try {
        let a = serverContext(provider, args[1], args[2], args[3], ["a/1"])
        try {
            let b = serverContext(provider, args[4], args[5], args[6], ["b/2"], minimum: TlsVersion.Tls13)
            try {
                let routes = TlsServerContextSelector([TlsServerNameRoute("peer.example.test", a), TlsServerNameRoute("alt.example.test", b)])
                let count = Int64.parse(args[7])
                spawnScoped {
                    let streams = LinuxStreamEngine()
                    try {
                        let net = LinuxNetworkEngine(streams: streams)
                        try {
                            let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
                            try {
                                let emit = { text: String => getStdOut().write("${text}\n".toArray()) }
                                emit(listener.localAddress.port.toString())
                                for (_ in 0..count) {
                                    let options = IOOptions(deadline: Some(net.clock.now() + 8 * Duration.second))
                                    let wire = HttpDuplex.of(listener.accept(options: options).views.direct)
                                    let session = try { TlsSession.accept(provider, routes, wire.reader, wire.writer, wire.resource, options: options) }
                                        catch (e: TlsServerNameException) { emit("SNI ${e.code}"); continue }
                                        catch (e: TlsException) { emit("TLS ${e.tlsCode}"); continue }
                                    try {
                                        let info = session.handshakeInfo().getOrThrow()
                                        let name = info.requestedServerName.getOrThrow(); let protocol = info.negotiatedAlpn.getOrThrow()
                                        let one = Array<Byte>(1, repeat: 0)
                                        if (session.read(one, options: options) != 1 || session.write(ByteView(one), options: options) != 1) {
                                            throw IllegalStateException("invalid route body")
                                        }
                                        session.close(options: options); emit("OK ${name} ${protocol} ${info.version}")
                                    } finally { if (!session.isClosed()) { session.abort() } }
                                }
                            } finally { listener.close() }
                        } finally { net.shutdown() }
                    } finally { streams.shutdown() }
                }.await()
            } finally { b.identity.privateKey.close() }
        } finally { a.identity.privateKey.close() }
    } finally { provider.close() }
    0
}
