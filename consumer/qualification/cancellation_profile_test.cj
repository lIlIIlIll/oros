/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/transport_stdnet/{m1_025_cancellation_profile,stdnet_transport}_test.cj.
 * A native no-progress observation replaces scheduler sleeps. Stopping a call
 * does not close an Oros connection: reuse it, then retire it explicitly. */
package oros_resolver_example

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{TcpConnection, TcpListenOptions, TcpSocketOptions, TcpStreamOptionName}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getVariable
import std.convert.Parsable
import std.net.IPSocketAddress
import std.runtime.{gc, getUsedHeapSize}
import std.time.MonoTime
import std.unittest.testmacro.*

// Scalar status only. Point 2 is OL_TEST_READ_NO_PROGRESS. The controller
// always releases the worker before joining a managed I/O task.
foreign {
    func ol_test_stream_read_barrier_arm_point(point: Int32): Int32
    func ol_test_stream_read_barrier_wait(timeout: Int32): Int32
    func ol_test_stream_read_barrier_bytes(): Int64
    func ol_test_stream_read_barrier_resume(): Int32
    func ol_test_write_poll_barrier_arm(): Int32
    func ol_test_write_barrier_wait(timeout: Int32): Int32
    func ol_test_write_barrier_resume(): Int32
}

private func profileCount(): Int64 {
    let n = Int64.parse(getVariable("OROS_CANCEL_ROUNDS") ?? "20")
    if (n < 1 || n > 1000) { throw IllegalArgumentException("Expected 1..1000 cancellation rounds") }
    n
}

private func sampleHeap(index: Int64): Unit {
    gc(heavy: true)
    println("NET06_HEAP scenario=cancellation index=${index} usedHeapBytes=${getUsedHeapSize()}")
}

private func readWindow(client: TcpConnection, peer: TcpConnection, index: Int64): Unit {
    let stop = CancellationSource()
    let buffer = [91u8]
    let reader = client.views.direct.reader.getOrThrow()
    require(unsafe { ol_test_stream_read_barrier_arm_point(2) } == 0, "read window in use")
    let reading = spawnScoped {
        expectIO(IOErrorKind.Cancelled, 0, { => reader.read(buffer, options: IOOptions(token: stop.token)); () })
    }
    let started = try {
        require(unsafe { ol_test_stream_read_barrier_wait(5000) == 1 && ol_test_stream_read_barrier_bytes() == -11 },
            "read did not reach EAGAIN")
        require(reading.tryAwait().isNone(), "read completed before stop")
        let start = MonoTime.now()
        stop.cancel()
        start
    } finally { require(unsafe { ol_test_stream_read_barrier_resume() } == 0, "read resume failed") }
    reading.await()
    let elapsed = (MonoTime.now() - started).toNanoseconds()
    require(buffer[0] == 91 && !client.views.direct.isClosed(), "cancel changed storage or retired the stream")
    let options = IOOptions().withTimeout(5 * Duration.second, reader.clock)
    writeAllDirect(peer.views.direct.writer.getOrThrow(), ByteView("x"), options: options)
    require(reader.read(buffer, options: options) == 1 && buffer[0] == b'x', "cancelled read retained ownership")
    println("OROS_CANCEL read index=${index} measured=${index > 0} elapsedNs=${elapsed} progress=0 reused=true")
}

private func writeWindow(client: TcpConnection, peer: TcpConnection, index: Int64): Unit {
    let writer = client.views.direct.writer.getOrThrow()
    let payload = Array<Byte>(65536, repeat: 37)
    let stop = CancellationSource()
    require(unsafe { ol_test_write_poll_barrier_arm() } == 0, "write window in use")
    let writing = spawnScoped {
        let options = IOOptions(token: stop.token)
        var sent: Int64 = 0
        try {
            for (_ in 0..16) {
                writeAllDirect(writer, ByteView(payload), options: options)
                sent += payload.size
            }
            throw IllegalStateException("backpressure missing at 1 MiB")
        } catch (error: IOException) {
            if (error.kind != IOErrorKind.Cancelled) { throw error }
            sent + error.transferred
        }
    }
    let started = try {
        require(unsafe { ol_test_write_barrier_wait(5000) } == 1 && writing.tryAwait().isNone(), "write not blocked")
        let start = MonoTime.now()
        stop.cancel()
        start
    } finally { require(unsafe { ol_test_write_barrier_resume() } == 0, "write resume failed") }
    let accepted = writing.await()
    let elapsed = (MonoTime.now() - started).toNanoseconds()
    require(accepted > 0 && accepted < 1048576 && !client.views.direct.isClosed(), "bad cancelled prefix")
    verifyPrefix(client, peer, accepted)
    println("OROS_CANCEL write index=${index} measured=${index > 0} elapsedNs=${elapsed} progress=${accepted} reused=true")
}

private func verifyPrefix(client: TcpConnection, peer: TcpConnection, accepted: Int64): Unit {
    let reader = peer.views.direct.reader.getOrThrow()
    let options = IOOptions().withTimeout(5 * Duration.second, reader.clock)
    let actual = Array<Byte>(accepted, repeat: 0)
    readExactDirect(reader, actual, options: options)
    for (byte in actual) { if (byte != 37) { throw IllegalStateException("prefix changed") } }
    writeAllDirect(client.views.direct.writer.getOrThrow(), ByteView("!"), options: options)
    require(reader.read(actual, options: options) == 1 && actual[0] == b'!', "cancelled suffix leaked")
}

private func profileConnections(net: LinuxNetworkEngine, rounds: Int64,
    exercise: (TcpConnection, TcpConnection, Int64) -> Unit): Unit {
    let listen = TcpListenOptions(receiveBufferBytes: Some(4096), accepted: Some(TcpSocketOptions(receiveBufferBytes: Some(4096))))
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0), listen, backlog: 16)
    var joined = 0
    var retired = 0
    try {
        sampleHeap(0)
        for (index in 0..=rounds) {
            let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
            let accepting = spawnScoped { listener.accept(options: options) }
            let client = net.connect(listener.localAddress, TcpSocketOptions(sendBufferBytes: Some(4096)), options: options)
            try {
                let peer = accepting.await()
                joined++
                try {
                    exercise(client, peer, index)
                    joined++
                    let _ = client.socketOptions.getOrThrow().get(TcpStreamOptionName.NoDelay)
                    client.views.direct.close(options: options)
                    require(peer.views.direct.reader.getOrThrow().read([0u8], options: options) == 0, "missing FIN")
                    peer.views.direct.close(options: options)
                    require(client.views.async.isClosed() && peer.views.async.isClosed(), "live binding after close")
                    retired++
                } finally { peer.views.direct.abort() }
            } finally { client.views.direct.abort() }
            if (index % max(1, rounds / 20) == 0 || index == rounds) { sampleHeap(index + 1) }
        }
    } finally { listener.close() }
    require(joined == 2 * (rounds + 1) && retired == rounds + 1, "unfinished cancellation sample")
    println("OROS_RETIRED pairs=${retired} joined=${joined} outstanding=${2 * retired - joined}")
}

private func runProfile(exercise: (TcpConnection, TcpConnection, Int64) -> Unit): Unit {
    let rounds = profileCount()
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try { spawnScoped { profileConnections(net, rounds, exercise) }.await() } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

@Test
func cancelledReadJoinsBothTasksAndRetiresEveryPair(): Unit { runProfile(readWindow) }

@Test
func blockedWriteRetiresOnlyItsAcceptedPrefix(): Unit { runProfile(writeWindow) }
