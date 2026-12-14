package oros_delivery_bench

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
import oros.io.{DirectReader, DirectStreamWriter, IOOptions}
import oros.net.{TcpConnection, TcpListenOptions, TcpSocketOptions}
import oros.time.{Clock, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxTcpListener}
import std.convert.Parsable
import std.net.IPSocketAddress
import std.time.MonoTime

/*
 * Independent Oros implementation of the upstream Wirestack M12-001
 * `tcp_partial` workload shape. It is not the historical Wirestack harness and
 * shares no artifact with it: one IPv4 loopback listener accepts exactly one
 * socket, both peers send the 128-byte pattern `byte = i % 251`, and every
 * public read/write request carries exactly `min(7, remaining)` bytes. The
 * server validates the complete 128-byte payload before echoing it, as the
 * upstream peer does.
 *
 * Timing boundary follows upstream `transport_tls.cj:74-96`: four untimed
 * exchanges, then one interval starting after the last warm-up and ending
 * after the measured server join, both connection closes and the listener
 * close. Setup (listen/connect/accept) and warm-ups are excluded. The single
 * measured row is `tcp-partial\t<roundTrips>\t<elapsed_ns>\t<checksum>`; at the
 * default 256 round trips the measured work transfers 65,536 bytes and sums to
 * 4,161,536 across both directions.
 *
 * The only timer is one session-level watchdog wake registered before setup and
 * detached after join; no per-request deadlines are installed. This is a local
 * correctness workload: it establishes nothing about STS history, H1/H2, TLS,
 * full delivery or performance, and claims no gain.
 */
private const TcpPartialPayloadBytes: Int64 = 128
private const TcpPartialRequestBytes: Int64 = 7
private const TcpPartialWarmups: Int64 = 4
private const TcpPartialDefaultRoundTrips: Int64 = 256
private const TcpPartialMaximumRoundTrips: Int64 = 65536

func tcpPartialMode(args: Array<String>): Unit {
    if (args.size < 1 || args.size > 2 || args[0] != "tcp-partial") {
        throw IllegalArgumentException("Expected 'tcp-partial' with at most one round-trip count")
    }
    let roundTrips = if (args.size == 2) { tcpPartialCount(args[1]) } else { TcpPartialDefaultRoundTrips }
    runTcpPartial(roundTrips)
}

/* Any count other than the default scales this workload for a smoke run; it is
 * not the comparable M12 shape and the reported totals scale with it. */
private func tcpPartialCount(text: String): Int64 {
    let count = try { Int64.parse(text) } catch (_: Exception) {
        throw IllegalArgumentException("tcp-partial round-trip count must be an integer")
    }
    if (count < 1 || count > TcpPartialMaximumRoundTrips) {
        throw IllegalArgumentException("tcp-partial round-trip count must be in 1..${TcpPartialMaximumRoundTrips}")
    }
    count
}

/* One wake for the whole session. Cancellation is a request stop on the same
 * token every I/O call already carries; there is no per-request deadline. */
private class TcpPartialWatchdog {
    let source = CancellationSource()
    private var wake: ?WakeToken = None

    init(clock: Clock) {
        let lifetime = Duration.second * 120
        wake = Some(clock.scheduleWake(clock.now() + lifetime, { => source.cancel() }))
    }

    func options(): IOOptions { IOOptions(token: source.token) }

    /* Detaches after the last I/O has retired, so a fired wake cannot linger. */
    func detach(): Unit {
        if (let Some(token) <- wake) {
            wake = None
            try { token.cancelWake() } catch (_: Exception) {} catch (_: Error) {}
        }
    }
}

private func tcpPartialPayload(): Array<Byte> {
    let payload = Array<Byte>(TcpPartialPayloadBytes, repeat: 0)
    for (i in 0..TcpPartialPayloadBytes) { payload[i] = UInt8(i % 251) }
    payload
}

private func tcpPartialSum(payload: Array<Byte>): Int64 {
    var sum: Int64 = 0
    for (value in payload) { sum += Int64(value) }
    sum
}

/*
 * `DirectReader.read` caps one request at the destination's own size, so the
 * exact `min(7, remaining)` bound is expressed by a preallocated table of
 * request-sized buffers. Each peer builds its own table before the measured
 * span, so no borrowed destination is written by two tasks at once and nothing
 * is allocated inside an exchange.
 */
private func tcpPartialRequests(): Array<Array<Byte>> {
    let table = Array<Array<Byte>>(TcpPartialRequestBytes + 1, repeat: Array<Byte>())
    for (size in 1..TcpPartialRequestBytes + 1) { table[size] = Array<Byte>(size, repeat: 0) }
    table
}

private func runTcpPartial(roundTrips: Int64): Unit {
    let payload = tcpPartialPayload()
    let patternSum = tcpPartialSum(payload)
    let streams = LinuxStreamEngine()
    try {
        let watchdog = TcpPartialWatchdog(streams.clock)
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                spawnScoped { => tcpPartialSession(net, payload, patternSum, roundTrips, watchdog.options()) }.await()
            } finally { net.shutdown() }
        } finally { watchdog.detach() }
    } finally { streams.shutdown() }
}

private func tcpPartialSession(net: LinuxNetworkEngine, payload: Array<Byte>, patternSum: Int64,
    roundTrips: Int64, options: IOOptions): Unit {
    let socketOptions = TcpSocketOptions(noDelay: true)
    let listener = net.listen(IPSocketAddress("127.0.0.1", 0), TcpListenOptions(accepted: Some(socketOptions)),
        options: options)
    try {
        let outgoing = net.connect(listener.localAddress, socketOptions, options: options)
        try {
            let incoming = listener.accept(options: options)
            try {
                if (outgoing.remoteAddress != listener.localAddress || incoming.localAddress != listener.localAddress ||
                    outgoing.localAddress != incoming.remoteAddress) {
                    throw IllegalStateException("tcp-partial endpoints are not reciprocal")
                }
                tcpPartialConnected(listener, outgoing, incoming, payload, patternSum, roundTrips, options)
            } finally { tcpPartialQuietClose(incoming) }
        } finally { tcpPartialQuietClose(outgoing) }
    } finally { listener.close() }
}

private func tcpPartialConnected(listener: LinuxTcpListener, outgoing: TcpConnection, incoming: TcpConnection,
    payload: Array<Byte>, patternSum: Int64, roundTrips: Int64, options: IOOptions): Unit {
    let clientReader = outgoing.views.direct.reader.getOrThrow()
    let clientWriter = outgoing.views.direct.writer.getOrThrow()
    /*
     * Two peers never share one borrowed request buffer: each side owns its own
     * table, allocated here before the measured span and before the peer starts.
     */
    let clientRequests = tcpPartialRequests()
    let serverRequests = tcpPartialRequests()
    let witness = Array<Int64>(2, repeat: 0)
    let latencies = Array<Int64>(roundTrips, repeat: 0)
    let server = spawnScoped {
        tcpPartialEcho(incoming, payload, patternSum, roundTrips, witness, serverRequests, options)
    }
    var failure: ?Exception = None
    var fatal: ?Error = None
    var checksum: Int64 = 0
    var elapsed: Int64 = 0
    try {
        /* Warm-ups are excluded, exactly as upstream's first four exchanges. */
        for (_ in 0..TcpPartialWarmups) {
            tcpPartialExchange(clientReader, clientWriter, payload, clientRequests, options)
        }
        let start = MonoTime.now()
        for (round in 0..roundTrips) {
            let roundStart = MonoTime.now()
            checksum += patternSum + tcpPartialExchange(clientReader, clientWriter, payload, clientRequests, options)
            latencies[round] = (MonoTime.now() - roundStart).toNanoseconds()
        }
        server.await()
        tcpPartialVerifyWitness(witness, patternSum, roundTrips, checksum)
        incoming.views.direct.close()
        outgoing.views.direct.close()
        listener.close()
        if (!incoming.views.direct.isClosed() || !outgoing.views.direct.isClosed()) {
            throw IllegalStateException("tcp-partial connection close did not join")
        }
        elapsed = (MonoTime.now() - start).toNanoseconds()
    } catch (caught: Exception) {
        failure = Some(caught)
    } catch (caught: Error) {
        fatal = Some(caught)
    }
    if (failure.isSome() || fatal.isSome()) {
        /* Release a peer blocked on the next payload, then join it. */
        tcpPartialQuietClose(outgoing)
        tcpPartialQuietJoin(server)
    } else {
        tcpPartialReport(listener.localAddress, patternSum, roundTrips, elapsed, latencies, witness)
    }
    if (let Some(caught) <- failure) { throw caught }
    if (let Some(caught) <- fatal) { throw caught }
}

/* One round trip: send the whole payload, then read and validate the echo. The
 * returned value is the received byte sum; the sent sum is added by the caller. */
private func tcpPartialExchange(reader: DirectReader, writer: DirectStreamWriter, payload: Array<Byte>,
    requests: Array<Array<Byte>>, options: IOOptions): Int64 {
    tcpPartialSend(writer, ByteView(payload), options)
    let expected = ByteView(payload)
    var received: Int64 = 0
    var offset: Int64 = 0
    while (offset < TcpPartialPayloadBytes) {
        let remaining = TcpPartialPayloadBytes - offset
        let request = requests[min(TcpPartialRequestBytes, remaining)]
        let count = reader.read(request, options: options)
        if (count <= 0) { throw IllegalStateException("tcp-partial echo ended before the payload completed") }
        for (i in 0..count) {
            let value = request[i]
            if (value != expected[offset + i]) {
                throw IllegalStateException("tcp-partial echo byte ${offset + i} changed")
            }
            received += Int64(value)
        }
        offset += count
    }
    received
}

/*
 * Upstream order: receive and validate all 128 bytes, then echo them. The echo
 * carries the same exact request bound, so short reads cannot move the write
 * boundaries either.
 */
private func tcpPartialEcho(incoming: TcpConnection, payload: Array<Byte>, patternSum: Int64, roundTrips: Int64,
    witness: Array<Int64>, requests: Array<Array<Byte>>, options: IOOptions): Unit {
    let reader = incoming.views.direct.reader.getOrThrow()
    let writer = incoming.views.direct.writer.getOrThrow()
    let assembled = Array<Byte>(TcpPartialPayloadBytes, repeat: 0)
    let expected = ByteView(payload)
    let exchanges = TcpPartialWarmups + roundTrips
    var bytes: Int64 = 0
    var checksum: Int64 = 0
    try {
        for (exchange in 0..exchanges) {
            var offset: Int64 = 0
            while (offset < TcpPartialPayloadBytes) {
                let remaining = TcpPartialPayloadBytes - offset
                let request = requests[min(TcpPartialRequestBytes, remaining)]
                let count = reader.read(request, options: options)
                if (count <= 0) { throw IllegalStateException("tcp-partial payload ended before it completed") }
                for (i in 0..count) {
                    if (request[i] != expected[offset + i]) {
                        throw IllegalStateException("tcp-partial payload byte ${offset + i} changed")
                    }
                }
                ByteView(request).slice(0, count).copyTo(assembled, destinationOffset: offset)
                offset += count
            }
            tcpPartialSend(writer, ByteView(assembled), options)
            if (exchange >= TcpPartialWarmups) {
                bytes += 2 * TcpPartialPayloadBytes
                checksum += 2 * patternSum
            }
        }
        witness[0] = bytes
        witness[1] = checksum
    } catch (caught: Exception) {
        /* Release a client blocked on the missing echo before reporting. */
        tcpPartialQuietAbort(incoming)
        throw caught
    } catch (caught: Error) {
        tcpPartialQuietAbort(incoming)
        throw caught
    }
}

private func tcpPartialSend(writer: DirectStreamWriter, payload: ByteView, options: IOOptions): Unit {
    var offset: Int64 = 0
    while (offset < payload.size) {
        let count = writer.write(payload.slice(offset, min(TcpPartialRequestBytes, payload.size - offset)),
            options: options)
        if (count <= 0) { throw IllegalStateException("tcp-partial write made no progress") }
        offset += count
    }
}

private func tcpPartialVerifyWitness(witness: Array<Int64>, patternSum: Int64, roundTrips: Int64,
    clientChecksum: Int64): Unit {
    let expectedChecksum = 2 * patternSum * roundTrips
    if (witness[0] != roundTrips * 2 * TcpPartialPayloadBytes || witness[1] != expectedChecksum ||
        clientChecksum != expectedChecksum) {
        throw IllegalStateException("tcp-partial totals differ: bytes=${witness[0]} server=${witness[1]} " +
            "client=${clientChecksum} expected=${expectedChecksum}")
    }
}

private func tcpPartialReport(endpoint: IPSocketAddress, patternSum: Int64, roundTrips: Int64, elapsed: Int64,
    latencies: Array<Int64>, witness: Array<Int64>): Unit {
    let bytes = 2 * TcpPartialPayloadBytes * roundTrips
    let checksum = 2 * patternSum * roundTrips
    let encoded = StringBuilder()
    for (i in 0..latencies.size) {
        if (i > 0) { encoded.append(",") }
        encoded.append(latencies[i])
    }
    eprintln("[tcp-partial] shape=m12-tcp-partial-independent endpoint=${endpoint} sockets=1 accepts=1 " +
        "reciprocal=ok payload=${TcpPartialPayloadBytes} request_cap=${TcpPartialRequestBytes} " +
        "order=receive-all-then-echo warmups=${TcpPartialWarmups} round_trips=${roundTrips} bytes=${bytes} " +
        "checksum=${checksum} server_bytes=${witness[0]} server_checksum=${witness[1]} " +
        "setup=excluded warmups=excluded join+connection_close+listener_close=timed watchdog=session " +
        "latencies_ns=[${encoded.toString()}]")
    println("tcp-partial\t${roundTrips}\t${elapsed}\t${checksum}")
}

private func tcpPartialQuietClose(connection: TcpConnection): Unit {
    try {
        if (!connection.views.direct.isClosed()) { connection.views.direct.close() }
    } catch (_: Exception) {
    } catch (_: Error) {
    }
}

private func tcpPartialQuietAbort(connection: TcpConnection): Unit {
    try {
        if (!connection.views.direct.isClosed()) { connection.views.direct.abort() }
    } catch (_: Exception) {
    } catch (_: Error) {
    }
}

private func tcpPartialQuietJoin(task: ScopeTask<Unit>): Unit {
    try { task.await() } catch (_: Exception) {} catch (_: Error) {}
}
