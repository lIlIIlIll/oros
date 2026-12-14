package oros_https_loopback_example

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.tls.{TlsClientContext, TlsErrorCode, TlsException, TlsHandshakeStep, TlsProvider, TlsReferenceIdentity,
    TlsRoutedServerProvider, TlsServerContextSelector, TlsServerNameErrorCode, TlsServerNameException, TlsServerNameSelectingEngine}
import std.sync.Monitor

private class Rendezvous {
    let gate = Monitor()
    var count = 0
    func meet(): Unit { synchronized(gate) { count++; gate.notifyAll(); while (count < 2) { gate.wait() } } }
}

private func rejectStep(code: TlsErrorCode, perform: () -> Unit): Unit {
    try { perform() } catch (e: TlsException) { if (e.tlsCode != code) { throw e }; return }
    throw IllegalStateException("unexpected successful raw TLS step")
}

func rawRouteContract(provider: TlsProvider, clientContext: TlsClientContext, routes: TlsServerContextSelector): Unit {
    let factory = (provider as TlsRoutedServerProvider).getOrThrow()
    for (mode in 0..4) {
        let server = factory.createRoutedServerEngine(routes)
        try {
            let selecting = (server as TlsServerNameSelectingEngine).getOrThrow()
            rejectStep(TlsErrorCode.ProtocolViolation, { => selecting.selectServerContext() })
            let name = if (mode == 3) { "not-routed.example.test" } else { "peer.example.test" }
            let client = provider.createClientEngine(clientContext, TlsReferenceIdentity.dns(name), serverName: Some(name), peerPort: None<UInt16>)
            try {
                let _ = client.handshakeStep()
                let size = client.pendingCiphertext()
                if (size <= 0 || size > 65536) { throw IllegalStateException("invalid TLS client flight") }
                let hello = Array<Byte>(size, repeat: 0)
                if (client.drainCiphertext(hello) != size || server.feedCiphertext(ByteView(hello)) != size) {
                    throw IllegalStateException("incomplete TLS hello transfer")
                }
                match (server.handshakeStep()) {
                    case TlsHandshakeStep.NeedServerSelection => ()
                    case _ => throw IllegalStateException("expected native SNI request")
                }
                if (mode == 0) { server.close() }
                else if (mode == 3) {
                    try {
                        selecting.selectServerContext(); throw IllegalStateException("unknown raw SNI was accepted")
                    } catch (e: TlsServerNameException) { if (e.code != TlsServerNameErrorCode.NoMatchingServerName) { throw e } }
                    rejectStep(TlsErrorCode.ProtocolViolation, { => selecting.selectServerContext() })
                    try { let _ = server.handshakeStep(); throw IllegalStateException("failed SNI resumed handshaking") }
                    catch (_: TlsException) { () }
                } else {
                    let start = Rendezvous()
                    let select = { => start.meet(); try { selecting.selectServerContext(); true } catch (e: TlsException) {
                        let expected = if (mode == 1) { TlsErrorCode.ProtocolViolation } else { TlsErrorCode.Closed }
                        if (e.tlsCode != expected) { throw e }; false
                    } }
                    let first = spawnScoped { select() }
                    if (mode == 1) {
                        let other = select()
                        if (first.await() == other) { throw IllegalStateException("SNI route was not selected exactly once") }
                    } else { start.meet(); server.close(); let _ = first.await() }
                }
                server.close(); server.close()
                rejectStep(TlsErrorCode.Closed, { => selecting.selectServerContext() })
                rejectStep(TlsErrorCode.Closed, { => let _ = server.handshakeStep() })
            } finally { client.close() }
        } finally { server.close() }
    }
}
