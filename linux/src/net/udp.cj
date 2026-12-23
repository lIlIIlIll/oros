package oros_linux.net

import oros.bytes.ByteView
import oros.io.{ClockedIO, IOErrorKind, IOException, IOOptions}
import oros.net.{Datagram, NetworkErrorCode, NetworkIOException, NetworkPhase, UdpReceiveResult, UdpSocketOptionName,
    UdpSocketSetting}
import oros.time.Clock
import std.net.{IPAddress, IPSocketAddress}

// The portable send and allocation limit also applies to IPv6; the original
// datagram length reported on truncation can be larger on that family.
private let MaximumUdpPayload = UdpReceiveResult.MaximumIpv4Payload

/** One UDP descriptor and one send and receive lane. Peer control excludes
 * both lanes, and conflicting operations do not queue. */
public class LinuxUdpSocket <: ClockedIO {
    private let bound: IPSocketAddress
    private let endpoint: DatagramEndpoint<IPSocketAddress>
    private var memberships: ?UdpMemberships = None

    init(engine: LinuxNetworkEngine, id: Int64, bound: IPSocketAddress) {
        this.bound = bound
        endpoint = DatagramEndpoint<IPSocketAddress>(engine, id)
    }

    public prop clock: Clock { get() { endpoint.clock } }
    public prop localAddress: IPSocketAddress { get() { bound } }
    public prop remoteAddress: ?IPSocketAddress { get() { endpoint.remoteAddress() } }

    /** Selects a default destination and filters new incoming datagrams in the kernel.
     * The target must have the socket's family and a nonzero port. */
    public func connect(destination: IPSocketAddress, options!: IOOptions = IOOptions()): Unit {
        validatePeer(destination)
        setPeer(Some(destination), options)
    }

    /** Clears the default destination and receive filter without changing the bound port. */
    public func disconnect(options!: IOOptions = IOOptions()): Unit { setPeer(None, options) }

    private func setPeer(next: ?IPSocketAddress, options: IOOptions): Unit {
        endpoint.borrow(DatagramLane.Peer, options, { =>
            if (next.isNone() && endpoint.activePeer().isNone()) {
                endpoint.publishPeer(None)
                return
            }
            let (status, site) = endpoint.engine.withUdpEndpoint(endpoint.id, options,
                { handle => changeNetworkUdpPeer(handle, next) })
            let issued = site != NetSocketStage.Unspecified
            try {
                try { options.checkActive(clock) }
                catch (stop: IOException) {
                    if (status >= 0) { throw stop }
                    throw IOException(stop.kind, 0, nativeStatus: -status, causes: [stop])
                }
                if (status < 0) {
                    throw udpPeerFailure(site, netCallFailure(status, "UDP peer control failed"), bound, next)
                }
                let actual: ?IPSocketAddress = if (next.isSome()) {
                    endpoint.engine.withUdpEndpoint(endpoint.id, options, { handle =>
                        Some(readNetworkAddress(handle, NetAddressSelector.Peer).getOrThrow())
                    })
                } else { None<IPSocketAddress> }
                endpoint.publishPeer(actual)
            } catch (failure: Exception) { retireUncertainPeer(issued); throw failure }
              catch (failure: Error) { retireUncertainPeer(issued); throw failure }
        })
    }

    private func retireUncertainPeer(issued: Bool): Unit {
        if (issued) { try { close() } catch (_: Exception) {} catch (_: Error) {} }
    }

    /** Sends exactly one datagram, including an empty payload, to the connected peer. */
    public func send(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        sendOne(None, source, options)
    }

    /** Sends a single datagram without changing the connection's peer or filter. */
    public func sendTo(destination: IPSocketAddress, source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        validatePeer(destination)
        sendOne(Some(destination), source, options)
    }

    private func sendOne(destination: ?IPSocketAddress, source: ByteView, options: IOOptions): Int64 {
        if (source.size > MaximumUdpPayload) {
            throw NetworkIOException(NetworkPhase.DatagramSend, NetworkErrorCode.MessageTooLarge,
                IOErrorKind.LimitExceeded, 0)
        }
        endpoint.borrow(DatagramLane.Send, options, { =>
            if (destination.isNone() && endpoint.activePeer().isNone()) {
                throw NetworkIOException(NetworkPhase.DatagramSend, NetworkErrorCode.NotConnected, IOErrorKind.Other, 0)
            }
            endpoint.engine.sendDatagram(endpoint.id, destination, source, options)
            source.size
        })
    }

    /** Receives exactly one datagram. A zero-capacity destination still consumes it. */
    public func receiveFrom(destination: Array<Byte>, options!: IOOptions = IOOptions()): Datagram {
        endpoint.borrow(DatagramLane.Receive, options,
            { => endpoint.engine.receiveDatagram(endpoint.id, destination, options) })
    }

    /** Receives into newly owned storage and exposes precisely the retained prefix. */
    public func receive(capacity: Int64, options!: IOOptions = IOOptions()): UdpReceiveResult {
        if (capacity < 0 || capacity > MaximumUdpPayload) {
            throw IllegalArgumentException("UDP receive capacity must be within 0..65507")
        }
        endpoint.borrow(DatagramLane.Receive, options, { =>
            endpoint.engine.checkDatagramReceiveCapacity(capacity)
            let storage = Array<Byte>(capacity, repeat: 0)
            let message = endpoint.engine.receiveDatagram(endpoint.id, storage, options)
            // The request has retired and no other caller has seen storage.
            UdpReceiveResult.takeOwnership(message, storage)
        })
    }

    /** Returns the effective kernel value. Booleans are 0 or 1; buffers are
     * bytes. Linux IPv4 cannot return an interface index for IP_MULTICAST_IF. */
    public func getOption(name: UdpSocketOptionName, options!: IOOptions = IOOptions()): Int64 {
        endpoint.borrow(DatagramLane.Peer, options, { =>
            endpoint.engine.withUdpEndpoint(endpoint.id, options,
                { handle => networkUdpOption(handle, udpOptionNumber(name), None, bound) })
        })
    }

    /** Preflights the full list before the first update. A native refusal or
     * stop between settings leaves the successfully applied prefix in effect. */
    public func configure(settings: Array<UdpSocketSetting>, options!: IOOptions = IOOptions()): Unit {
        let prepared = prepareUdpSettings(settings, bound.isIPv6())
        endpoint.borrow(DatagramLane.Peer, options, { =>
            for ((name, value) in prepared) {
                let _ = endpoint.engine.withUdpEndpoint(endpoint.id, options,
                    { handle => networkUdpOption(handle, name, Some(value), bound) })
            }
        })
    }

    /** Joins one multicast group; at most 16 group/interface pairs are owned. */
    public func joinMulticastGroup(group: IPAddress, interfaceIndex!: UInt32 = 0, options!: IOOptions = IOOptions()): Unit {
        changeMembership(UdpMembership(group, interfaceIndex, bound.isIPv6()), true, options)
    }

    /** Leaves the exact group/interface used to join. Zero denotes the default
     * interface and cannot be mixed with other interfaces for that group. */
    public func leaveMulticastGroup(group: IPAddress, interfaceIndex!: UInt32 = 0, options!: IOOptions = IOOptions()): Unit {
        changeMembership(UdpMembership(group, interfaceIndex, bound.isIPv6()), false, options)
    }

    private func changeMembership(request: UdpMembership, join: Bool, options: IOOptions): Unit {
        endpoint.borrow(DatagramLane.Peer, options, { =>
            if (memberships.isNone()) { memberships = Some(UdpMemberships()) }
            memberships.getOrThrow().apply(request, join, { =>
                endpoint.engine.withUdpEndpoint(endpoint.id, options, { handle =>
                    networkUdpMembership(handle, request.parts, request.index, join, bound)
                })
            })
        })
    }

    /** Seals admission and joins retirement of this endpoint, not the engine. */
    public func close(): Unit { endpoint.close() }

    private func validatePeer(destination: IPSocketAddress): Unit {
        if (destination.port == 0) { throw IllegalArgumentException("UDP peer port must be nonzero") }
        if (bound.isIPv6() != destination.isIPv6()) {
            throw NetworkIOException(NetworkPhase.AddressSelection, NetworkErrorCode.UnsupportedFamily, IOErrorKind.Other, 0)
        }
    }
}
