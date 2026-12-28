package oros_delivery_bench

import oros.concurrent.spawnScoped
import oros.io.IOOptions
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.net.{IPSocketAddress, TcpSocket}
import std.time.MonoTime

// Both receiver legs reuse a whole destination and check each byte in the measured span.
// Bytes copied by a provider cannot be inferred from the number of successful reads.
private func receive(total: Int64, read: (Array<Byte>) -> Int64): Unit {
    let buffer = Array<Byte>(65536, repeat: 0)
    var bytes = 0i64
    var calls = 0i64
    let start = MonoTime.now()
    while (bytes < total) {
        let n = read(buffer)
        if (n <= 0 || n > total - bytes) { throw IllegalStateException("Bad receive length") }
        for (i in 0..n) {
            if (buffer[i] != 37u8) { throw IllegalStateException("Bad received byte") }
        }
        bytes += n
        calls++
    }
    let elapsed = (MonoTime.now() - start).toNanoseconds()
    println("receive\t${bytes}\t${elapsed}\t${calls}")
}

private func receiveDirect(port: UInt16, total: Int64): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let options = IOOptions().withTimeout(60 * Duration.second, net.clock)
            let peer = net.connect(IPSocketAddress("127.0.0.1", port), options: options)
            try {
                let reader = peer.views.direct.reader.getOrThrow()
                receive(total, { buf => reader.read(buf, options: options) })
            } finally { peer.views.direct.close(options: options) }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

main(args: Array<String>) {
    if (args.isEmpty()) { throw IllegalArgumentException("Missing workload") }
    match (args[0]) {
        case "tcp-partial" => tcpPartialMode(args)
        case "h1-keep-alive" => http1KeepAliveMode(args)
        case "operation-context" => operationContextMode(args)
        case "raw" | "direct" =>
            if (args.size != 3) { throw IllegalArgumentException("Expected PORT BYTES") }
            let port = UInt16.parse(args[1])
            let total = Int64.parse(args[2])
            if (port == 0 || total < 1 || total > 104857600) { throw IllegalArgumentException("Invalid transfer") }
            if (args[0] == "direct") {
                spawnScoped { receiveDirect(port, total) }.await()
            } else {
                let socket = TcpSocket("127.0.0.1", port)
                try {
                    socket.connect(timeout: Some(5 * Duration.second))
                    socket.readTimeout = Some(60 * Duration.second)
                    receive(total, { buf => socket.read(buf) })
                } finally { socket.close() }
            }
        case _ => throw IllegalArgumentException("Unknown workload")
    }
}
