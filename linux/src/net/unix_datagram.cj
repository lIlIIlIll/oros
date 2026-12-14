package oros_linux.net

import oros.bytes.ByteView
import oros.io.{ClockedIO, IOErrorKind, IOOptions}
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase, UnixDatagram, UnixDatagramReceiveResult, UnixEndpoint}
import oros.time.Clock

/** One bound Unix datagram endpoint. Peer changes exclude both data lanes. */
public class LinuxUnixDatagramSocket <: ClockedIO {
    private let endpoint: DatagramEndpoint<UnixEndpoint>
    public let localAddress: UnixEndpoint

    init(engine: LinuxNetworkEngine, id: Int64, address: UnixEndpoint) {
        endpoint = DatagramEndpoint<UnixEndpoint>(engine, id)
        localAddress = address
    }

    public prop clock: Clock { get() { endpoint.clock } }
    public prop remoteAddress: ?UnixEndpoint { get() { endpoint.remoteAddress() } }

    /** Installs the kernel receive filter and selects a default destination. */
    public func connect(peer: UnixEndpoint, options!: IOOptions = IOOptions()): Unit {
        let kind = namedUnixKind(peer)
        endpoint.borrow(DatagramLane.Peer, options, { => endpoint.engine.connectUnixDatagram(endpoint, peer, kind, options) })
    }

    /** Sends one datagram (including an empty one) to the current kernel peer. */
    public func send(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        endpoint.borrow(DatagramLane.Send, options, { =>
            if (endpoint.activePeer().isNone()) {
                throw NetworkIOException(NetworkPhase.DatagramSend, NetworkErrorCode.NotConnected, IOErrorKind.Other, 0)
            }
            endpoint.engine.sendUnixDatagram(endpoint.id, None, source, options)
        })
    }

    /** Sends one datagram without changing the connected peer. */
    public func sendTo(peer: UnixEndpoint, source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        let kind = namedUnixKind(peer)
        endpoint.borrow(DatagramLane.Send, options,
            { => endpoint.engine.sendUnixDatagram(endpoint.id, Some((peer, kind)), source, options) })
    }

    /** Consumes one datagram and copies at most destination.size bytes. */
    public func receiveFrom(destination: Array<Byte>, options!: IOOptions = IOOptions()): UnixDatagram {
        endpoint.borrow(DatagramLane.Receive, options,
            { => endpoint.engine.receiveUnixDatagram(endpoint.id, destination, options) })
    }

    /** Allocates at most the requested capacity under the engine's payload budget. */
    public func receive(capacity: Int64, options!: IOOptions = IOOptions()): UnixDatagramReceiveResult {
        if (capacity < 0) { throw IllegalArgumentException("Unix datagram receive capacity cannot be negative") }
        endpoint.borrow(DatagramLane.Receive, options, { =>
            endpoint.engine.checkDatagramReceiveCapacity(capacity)
            let storage = Array<Byte>(capacity, repeat: 0)
            let message = endpoint.engine.receiveUnixDatagram(endpoint.id, storage, options)
            UnixDatagramReceiveResult(message, ByteView(storage).slice(0, message.transferred))
        })
    }

    /** Fences admission and waits for this endpoint to retire. It never unlinks a path. */
    public func close(): Unit { endpoint.close() }
}
