package oros_websocket_loopback_example

import oros.concurrent.spawnScoped
import oros.http.*
import oros.io.IOOptions
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import oros_linux_http_crypto.OpenSslWebSocketCrypto
import std.net.IPAddress

private func check(value: Bool): Unit {
    if (!value) { throw IllegalStateException("unexpected WebSocket peer result") }
}

main(args: Array<String>): Int64 {
    if (args.size != 1 && args.size != 2) { return 2 }
    let url = WebSocketUrl.parse(args[0])
    let proxy = if (args.size == 2) {
        let endpoint = HttpOrigin.parse(args[1])
        Some(HttpProxyConfig(HttpProxyEndpoint.address(IPAddress.parse(endpoint.endpointHost), UInt16(endpoint.port))))
    } else { None<HttpProxyConfig> }
    spawnScoped {
        let streams = LinuxStreamEngine()
        try {
            let network = LinuxNetworkEngine(streams: streams)
            try {
                let route = HttpRoute(HttpCleartextAssembly(network), proxy: proxy)
                let options = IOOptions().withTimeout(8 * Duration.second, route.clock)
                let session = connectWebSocket(route, url, OpenSslWebSocketCrypto(), protocols: ["chat"], options: options)
                try {
                    check(session.subProtocol == Some("chat"))
                    let first = session.receive(options: options)
                    check(first.opcode == WebSocketOpcode.Text && !first.finalFragment && first.payload == [0xe2u8])
                    let ping = session.receive(options: options)
                    check(ping.opcode == WebSocketOpcode.Ping && ping.payload == "ping".toArray())
                    let end = session.receive(options: options)
                    check(end.opcode == WebSocketOpcode.Continuation && end.finalFragment && end.payload == [0x82u8,0xacu8])
                    session.send(WebSocketFrame(WebSocketOpcode.Text, payload: "€".toArray()), options: options)
                    session.send(WebSocketFrame(WebSocketOpcode.Binary, payload: [0,255,42]), options: options)
                    let closing = session.receive(options: options)
                    check(closing.opcode == WebSocketOpcode.Close && closing.payload == [3u8,232u8] && session.isClosed())
                } finally { session.close() }
            } finally { network.shutdown() }
        } finally { streams.shutdown() }
    }.await()
    println("PASS websocket-loopback")
    0
}