package oros.net

import oros.bytes.ByteView
import oros.io.{ClockedIO, IOException, IOOptions, StreamViews}
import std.net.{IPAddress, IPSocketAddress}

/* Resolution policy is selected by the caller; importing net does not do DNS. */
public interface Resolver <: ClockedIO {
    func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress>
}

/* Numeric addresses do not query or require a resolver. The next acquisition
 * still checks the original options before it touches an OS socket. */
public func resolveEndpoints(host: String, port: UInt16, resolver: Option<Resolver>,
    options!: IOOptions = IOOptions()): Array<IPSocketAddress> {
    resolveEndpoints(host, port, resolver, NetworkTimeoutPolicy(), options: options)
}

public func resolveEndpoints(host: String, port: UInt16, resolver: Option<Resolver>,
    timeouts: NetworkTimeoutPolicy, options!: IOOptions = IOOptions(), observer!: ?NetworkObserver = None): Array<IPSocketAddress> {
    if (host.isEmpty() || host.contains("\u{0}")) {
        throw IllegalArgumentException("An endpoint requires a nonempty host without NUL")
    }
    if (let Some(address) <- IPAddress.tryParse(host)) {
        // Numeric projection neither queries the resolver nor enters a DNS budget.
        if (let Some(sink) <- observer) { sink.literalWithoutQuery(resolver) }
        return [IPSocketAddress(address, port)]
    }
    if (let Some(policy) <- resolver) {
        let clock = policy.clock
        let dns = NetworkBudget(clock, options: options, policy: timeouts).forStage(NetworkStage.Dns)
        dns.options.checkActive(clock)
        if (let Some(sink) <- observer) {
            let (addresses, _) = observeNetworkCall(sink, None, clock, dns, { => policy.resolve(host, port, options: dns.options) })
            return addresses
        }
        return policy.resolve(host, port, options: dns.options)
    }
    throw IllegalStateException("Resolving a hostname requires an explicit resolver")
}

/* The stream views share one admitted duplex binding. */
public struct TcpConnection {
    public let localAddress: IPSocketAddress
    public let remoteAddress: IPSocketAddress
    public let views: StreamViews

    public init(localAddress: IPSocketAddress, remoteAddress: IPSocketAddress, views: StreamViews) {
        this.localAddress = localAddress
        this.remoteAddress = remoteAddress
        this.views = views
    }

    /** Annotate the original failure of a caller-identified operation on this
     * established stream. Uses only the delivery snapshots, even after close.
     * Receive, Send, GetOption, SetOption and Shutdown are active operations;
     * Close is terminal. Other operations throw IllegalArgumentException.
     * Does not perform I/O, infer the operation from errno or authorize retry. */
    public func failure(operation: SocketOperation, cause: IOException): SocketFailure {
        let stage = match (operation) {
            case Close => SocketFailureStage.Closing
            case GetOption | SetOption | Receive | Send | Shutdown => SocketFailureStage.Active
            case _ => throw IllegalArgumentException("Not an established TCP stream operation")
        }
        let facts = SocketEndpointEvidence(observedLocal: Some(SocketEndpoint.Internet(localAddress)),
            observedRemote: Some(SocketEndpoint.Internet(remoteAddress)))
        SocketFailure(stage, operation, cause, endpoints: Some(facts))
    }

    /** Runtime option capability of this connected stream, computed from its own
     * binding. `None` when the views were not assembled through the TCP option
     * entry point; no field is stored for it. */
    public prop socketOptions: Option<TcpStreamOptions> {
        get() { tcpStreamOptions(views) }
    }

    /** Borrow the binding's optional receive shutdown; this connection still owns both views. */
    public prop readShutdown: Option<TcpReadShutdown> {
        get() { tcpReadShutdown(views) }
    }
}

public interface TcpDialer <: ClockedIO {
    func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection
}

/* Closing a listener stops acquisition, not the connections it transferred. */
public interface TcpListener <: ClockedIO {
    prop localAddress: IPSocketAddress
    func accept(options!: IOOptions): TcpConnection
    func close(): Unit
}

public struct Datagram {
    public let source: IPSocketAddress
    public let transferred: Int64
    public let datagramBytes: Int64

    public init(source: IPSocketAddress, transferred: Int64, datagramBytes: Int64) {
        if (transferred < 0 || datagramBytes < transferred) {
            throw IllegalArgumentException("Datagram prefix must fit the datagram")
        }
        this.source = source
        this.transferred = transferred
        this.datagramBytes = datagramBytes
    }

    public prop truncated: Bool { get() { transferred < datagramBytes } }
}

/* Each call handles exactly one datagram, including an empty datagram. */
public interface DatagramSocket <: ClockedIO {
    prop localAddress: IPSocketAddress
    func sendTo(peer: IPSocketAddress, source: ByteView, options!: IOOptions): Unit
    func receiveFrom(destination: Array<Byte>, options!: IOOptions): Datagram
    func close(): Unit
}

/** A read-only retained prefix with separately reported original packet length. */
public struct UdpReceiveResult {
    public let datagram: Datagram
    public let payload: ByteView

    /** Maximum original IPv4 payload, excluding IPv4 and UDP headers. */
    public static let MaximumIpv4Payload: Int64 = 65507

    /** Snapshot just the supplied range. A mismatched prefix or excessive
     * IPv4 packet length is rejected before copying. */
    public init(datagram: Datagram, payload: ByteView) {
        checkLength(datagram)
        if (payload.size != datagram.transferred) {
            throw IllegalArgumentException("UDP payload must match the reported datagram prefix")
        }
        this.datagram = datagram
        this.payload = if (payload.size == 0) { ByteView.empty } else { ByteView(payload.toArray()) }
    }

    /** Transfer exclusive storage without copying. On success the caller must
     * relinquish every writable alias, including slices. On failure it retains
     * ownership. A nonempty prefix retains the entire array. */
    public static func takeOwnership(datagram: Datagram, storage: Array<Byte>): UdpReceiveResult {
        checkLength(datagram)
        if (datagram.transferred > storage.size) {
            throw IllegalArgumentException("UDP storage is shorter than the reported prefix")
        }
        UdpReceiveResult(storage, datagram)
    }

    private init(storage: Array<Byte>, datagram: Datagram) {
        this.datagram = datagram
        payload = if (datagram.transferred == 0) { ByteView.empty }
            else { ByteView(storage).slice(0, datagram.transferred) }
    }

    private static func checkLength(datagram: Datagram): Unit {
        if (datagram.datagramBytes > MaximumIpv4Payload && !datagram.source.isIPv6()) {
            throw IllegalArgumentException("IPv4 UDP datagram exceeds the payload limit")
        }
    }
}
