/* Adapted from Wirestack src/internal/transport_stdnet/m1_027_operation_context_profile_test.cj
 * at d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0). Observation belongs
 * to the TCP route, not IOOptions. Only the timeout setter is a raw SDK control. */
package oros_delivery_bench

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, CancellationToken, spawnScoped}
import oros.io.{DirectReader, IOOptions, writeAllDirect}
import oros.net.{NetworkEventBuffer, NetworkObserver, NetworkTraceContext, TcpConnector, TcpListener}
import oros.time.SystemClock
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.net.{IPSocketAddress, TcpSocket}
import std.sync.AtomicBool
import std.time.MonoTime

private func profileStage(name: String, iterations: Int64, expected: Int64, work: () -> Int64): Unit {
    let start = MonoTime.now()
    let sum = work()
    let nanos = (MonoTime.now() - start).toNanoseconds()
    if (sum != expected || nanos < 0) { throw IllegalStateException("Invalid ${name} sample: ${sum}") }
    println("M127_PROFILE stage=${name} iterations=${iterations} durationNs=${nanos} checksum=${sum}")
}

private func controlLoop(n: Int64): Unit {
    profileStage("control-loop", n, n / 2) { =>
        var sum = 0
        for (index in 0..n) { sum += index & 1 }
        sum
    }
}

private func contextCheck(name: String, options: IOOptions, n: Int64): Unit {
    let clock = SystemClock()
    profileStage(name, n, 0) { =>
        var sum = 0
        for (_ in 0..n) {
            if (options.token.isCancellationRequested) { sum++ }
            if (let Some(deadline) <- options.deadline && clock.now() >= deadline) { sum++ }
        }
        sum
    }
}

private func registrationProfile(name: String, token: CancellationToken, n: Int64): Unit {
    profileStage(name, n, n) { =>
        var sum = 0
        for (_ in 0..n) {
            let registration = token.subscribe { => throw IllegalStateException("Unexpected stop") }
            registration.unsubscribe()
            sum++
        }
        sum
    }
}

private func operationGate(n: Int64): Unit {
    profileStage("operation-gate", n, n) { =>
        var sum = 0
        for (_ in 0..n) {
            if (AtomicBool(true).compareAndSwap(true, false)) { sum++ }
        }
        sum
    }
}

private func emptyBackgroundRead(reader: DirectReader, n: Int64): Unit {
    let empty = Array<Byte>()
    let options = IOOptions()
    profileStage("empty-background-read", n, n) { =>
        var sum = 0
        for (_ in 0..n) { sum += reader.read(empty, options: options) + 1 }
        sum
    }
}

private func readyRead(name: String, reader: DirectReader, n: Int64): Unit {
    let byte = [0u8]
    let options = IOOptions()
    profileStage(name, n, n * 38) { =>
        var sum = 0
        for (_ in 0..n) {
            let count = reader.read(byte, options: options)
            if (count != 1 || byte[0] != 37) { throw IllegalStateException("Bad ready read") }
            sum += count + Int64(byte[0])
        }
        sum
    }
    if (reader.read(byte, options: options) != 0) { throw IllegalStateException("Expected exact EOF") }
}

private func transferProfile(net: LinuxNetworkEngine, listener: TcpListener, observed: Bool, n: Int64): Unit {
    let events = NetworkEventBuffer()
    let observer = if (observed) { Some(NetworkObserver(events, trace: Some(NetworkTraceContext("m1-027-profile")))) }
        else { None<NetworkObserver> }
    let connector = TcpConnector(net, observer: observer)
    let options = IOOptions().withTimeout(10 * Duration.second, net.clock)
    let client = connector.connect("127.0.0.1", listener.localAddress.port, options: options)
    try {
        let server = listener.accept(options: options)
        try {
            let reader = client.views.direct.reader.getOrThrow()
            if (!observed) { emptyBackgroundRead(reader, n) }
            let writer = server.views.direct.writer.getOrThrow()
            writeAllDirect(writer, ByteView(Array<Byte>(n, repeat: 37)), options: options)
            writer.shutdownWrite(options: options)
            let batch = events.drain()
            if (observed != !batch.isEmpty()) { throw IllegalStateException("Wrong route observation") }
            for (event in batch) {
                if (event.trace.map({ trace => trace.traceId }) != Some("m1-027-profile")) {
                    throw IllegalStateException("Missing connection trace")
                }
            }
            readyRead(if (observed) { "ready-observed-read" } else { "ready-background-read" }, reader, n)
        } finally { server.views.direct.abort() }
    } finally { client.views.direct.abort() }
}

private func noneReadTimeoutAssignment(listener: TcpListener, n: Int64): Unit {
    let socket = TcpSocket("127.0.0.1", listener.localAddress.port)
    try {
        socket.connect(timeout: Some(5 * Duration.second))
        let peer = listener.accept(options: IOOptions().withTimeout(5 * Duration.second, listener.clock))
        try {
            profileStage("none-read-timeout-assignment", n, n) { =>
                var sum = 0
                for (_ in 0..n) {
                    socket.readTimeout = None<Duration>
                    sum++
                }
                sum
            }
            if (socket.readTimeout.isSome()) { throw IllegalStateException("Raw timeout was not cleared") }
        } finally { peer.views.direct.abort() }
    } finally { socket.close() }
}

func operationContextMode(args: Array<String>): Unit {
    if (args.size > 2) { throw IllegalArgumentException("Expected operation-context [iterations]") }
    let n = if (args.size == 2) { Int64.parse(args[1]) } else { 10000i64 }
    // The entire ready payload must fit before reads begin, without a peer task.
    if (n < 1 || n > 10000) { throw IllegalArgumentException("Iterations must be in 1..10000") }
    controlLoop(n)
    contextCheck("background-context-check", IOOptions(), n)
    contextCheck("deadline-check", IOOptions(deadline: Some(SystemClock().now() + 24 * Duration.hour)), n)
    registrationProfile("none-cancellation-registration", CancellationToken.none, n)
    let source = CancellationSource()
    registrationProfile("cancellable-registration", source.token, n)
    source.cancel()
    operationGate(n)
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            spawnScoped {
                let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
                try {
                    transferProfile(net, listener, false, n)
                    noneReadTimeoutAssignment(listener, n)
                    transferProfile(net, listener, true, n)
                } finally { listener.close() }
            }.await()
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}
