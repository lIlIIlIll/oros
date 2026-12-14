package oros_race_loopback

import oros.bytes.ByteView
import oros.concurrent.CancellationSource
import oros.encoding.hexDecode
import oros.io.{IOErrorKind, IOException, IOOptions, StreamViews, readExactDirect, writeAllDirect}
import oros.net.{NetworkIOException, NetworkPhase, UnixEndpoint, UnixEndpointKind}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxUnixDatagramSocket}
import std.net.IPSocketAddress

private func requireDatagram(predicate: Bool, message: String): Unit {
    if (!predicate) { throw IllegalStateException(message) }
}

private func datagramName(dialect: String, encoded: String): UnixEndpoint {
    let bytes = ByteView(hexDecode(encoded))
    if (dialect == "abstract") { UnixEndpoint.abstractName(bytes) } else { UnixEndpoint.pathname(bytes) }
}

private func datagramPeerStep(witness: StreamViews, report: String, options: IOOptions): Unit {
    writeAllDirect(witness.direct.writer.getOrThrow(), ByteView(report + "\n"), options: options)
    let permission = Array<Byte>(1, repeat: 0)
    readExactDirect(witness.direct.reader.getOrThrow(), permission, options: options)
    requireDatagram(permission[0] == b'1', "missing independent datagram witness")
}

private func requireDatagramStop(expected: IOErrorKind, body: () -> Unit): Unit {
    try { body() }
    catch (failure: IOException) {
        requireDatagram(failure.kind == expected && failure.transferred == 0 && failure.nativeStatus == 0,
            "datagram refusal changed stop identity, progress or native status")
        return
    }
    throw IllegalStateException("a stopped datagram operation succeeded")
}

private func verifyDatagramReceive(socket: LinuxUnixDatagramSocket, remote: UnixEndpoint, options: IOOptions): Unit {
    let prefix = socket.receive(2, options: options)
    requireDatagram(prefix.datagram.source == remote && prefix.datagram.transferred == 2 && prefix.datagram.datagramBytes == 5 &&
        prefix.datagram.truncated && prefix.payload.toArray() == [0u8, 0xffu8], "owned prefix or raw sender was lost")
    let empty = socket.receive(0, options: options)
    requireDatagram(empty.datagram.source == remote && empty.datagram.datagramBytes == 0 &&
        !empty.datagram.truncated && empty.payload.size == 0, "empty datagram was lost or mistaken for EOF")
    let byte = Array<Byte>(2, repeat: b'!')
    let unnamed = socket.receiveFrom(byte, options: options)
    requireDatagram(unnamed.source == UnixEndpoint.unnamed() && unnamed.datagramBytes == 1 && unnamed.transferred == 1 &&
        byte == [b'u', b'!'], "unnamed sender or retained destination suffix was lost")
    let noSpace = socket.receive(0, options: options)
    requireDatagram(noSpace.datagram.source == remote && noSpace.datagram.datagramBytes == 1 &&
        noSpace.datagram.transferred == 0 && noSpace.datagram.truncated, "zero capacity did not consume the next packet")
    requireDatagram(socket.sendTo(remote, ByteView.empty, options: options) == 0, "empty datagram send was not exact")
}

private func verifyDatagramFilter(socket: LinuxUnixDatagramSocket, remote: UnixEndpoint, witness: StreamViews,
    options: IOOptions): Unit {
    socket.connect(remote, options: options)
    requireDatagram(socket.remoteAddress == Some(remote), "connected peer differs from the kernel peer")
    datagramPeerStep(witness, "UNIX DATAGRAM CONNECTED", options)
    let admitted = socket.receive(1, options: options)
    requireDatagram(admitted.datagram.source == remote && admitted.payload.toArray() == [b'p'],
        "kernel filter admitted the wrong peer")
    requireDatagram(socket.send(ByteView("old"), options: options) == 3, "connected send changed the packet size")
}

private func requireDatagramRefusal(socket: LinuxUnixDatagramSocket, missing: UnixEndpoint, errno: Int32): Unit {
    try { socket.connect(missing) }
    catch (failure: NetworkIOException) {
        requireDatagram(failure.nativeStatus == errno && failure.transferred == 0,
            "peer refusal errno=${failure.nativeStatus}, transferred=${failure.transferred}; expected ${errno}/0")
        match (failure.phase) { case NetworkPhase.UnixSocket => return; case _ => throw failure }
    }
    throw IllegalStateException("a missing Unix datagram peer was selected")
}

func qualifyUnixDatagram(dialect: String, ownHex: String, peerHex: String, missingHex: String,
    witness: IPSocketAddress): Unit {
    let own = datagramName(dialect, ownHex)
    let remote = datagramName(dialect, peerHex)
    let missing = datagramName(dialect, missingHex)
    let streams = LinuxStreamEngine()
    try {
        let network = LinuxNetworkEngine(streams: streams, payloadCapacity: 16)
        try {
            let budget = IOOptions().withTimeout(18 * Duration.second, network.clock)
            let control = network.connect(witness, options: budget).views
            try { exchangeUnixDatagrams(network, own, remote, missing, control, budget) }
            finally { control.direct.close() }
        } finally { network.shutdown() }
    } finally { streams.shutdown() }
    println("PASS unix datagram ${dialect}")
}

private func exchangeUnixDatagrams(network: LinuxNetworkEngine, own: UnixEndpoint, remote: UnixEndpoint,
    missing: UnixEndpoint, witness: StreamViews, budget: IOOptions): Unit {
    let socket = network.bindUnixDatagram(own, options: budget)
    try {
        requireDatagram(socket.localAddress == own && socket.remoteAddress.isNone(), "bind fabricated a peer")
        let stop = CancellationSource()
        stop.cancel()
        requireDatagramStop(IOErrorKind.Cancelled, { => socket.sendTo(remote, ByteView("cancelled"),
            options: IOOptions(token: stop.token)); () })
        requireDatagramStop(IOErrorKind.TimedOut,
            { => socket.receive(1, options: IOOptions(deadline: Some(socket.clock.now()))); () })
        requireDatagramStop(IOErrorKind.LimitExceeded, { => socket.receive(17); () })
        datagramPeerStep(witness, "UNIX DATAGRAM BOUND", budget)
        verifyDatagramReceive(socket, remote, budget)
        verifyDatagramFilter(socket, remote, witness, budget)
        match (remote.kind) {
            case UnixEndpointKind.Pathname =>
                requireDatagram(socket.sendTo(remote, ByteView("new"), options: budget) == 3,
                    "explicit pathname send did not report its accepted bytes")
                requireDatagramRefusal(socket, missing, 2)
            case UnixEndpointKind.Abstract => requireDatagramRefusal(socket, missing, 111)
            case UnixEndpointKind.Unnamed => throw IllegalArgumentException("a datagram witness needs a named peer")
        }
        requireDatagram(socket.remoteAddress == Some(remote), "refused peer update replaced the old peer")
    } finally { socket.close() }
    requireDatagram(socket.remoteAddress.isNone(), "closed datagram still reports a peer")
    requireDatagramStop(IOErrorKind.Closed, { => socket.send(ByteView.empty); () })
    datagramPeerStep(witness, "UNIX DATAGRAM CLOSED", budget)
}
