/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/net/{dns_client,m9_002_socket_option}_test.cj. Compare ports with an independent peer. */
package oros_dns_loopback

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{DnsClient, DnsClientConfig, DnsError, DnsRecordType, DnsResolveReason, NetworkErrorCode,
    NetworkIOException, NetworkPhase, SocketEndpoint, SocketFailureStage, SocketOperation, UdpSocketOptionName,
    UdpSocketSetting}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxDnsTransactionIds, LinuxNetworkEngine, LinuxUdpSocket}
import std.convert.Parsable
import std.env.getVariable
import std.net.{IPAddress, IPSocketAddress}
import std.unittest.*
import std.unittest.testmacro.*

private func withEvidenceNetwork(run: (LinuxNetworkEngine) -> Unit): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try { spawnScoped { run(net) }.await() } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

@Test
func failedDnsExchangeReportsOnlyItsOwnTransportPort(): Unit {
    let port = getVariable("OROS_DNS_PEER_PORT") ?? throw IllegalStateException("Missing DNS peer")
    let server = IPSocketAddress("127.0.0.1", UInt16.parse(port))
    withEvidenceNetwork { net =>
        let config = DnsClientConfig(nameservers: [server], attempts: 1, queryTimeout: Duration.second)
        let client = DnsClient(config: config, udp: { address => net.bindDatagram(address) }, tcp: net,
            ids: LinuxDnsTransactionIds(), clock: net.clock)
        try {
            for (mode in ["udp", "tcp", "dial"]) {
                let failure = @AssertThrows[DnsError](client.query("peer.example.test", DnsRecordType.A))
                @Expect(failure.nameserver, Some(server))
                @Assert(failure.causes.size, 1)
                let cause = (failure.causes[0] as IOException) ?? throw IllegalStateException("Missing I/O failure")
                @Expect(failure.transferred, 0)
                if (mode == "udp") {
                    @Expect(match (failure.reason) { case TimedOut => true; case _ => false })
                    @Expect(cause.kind, IOErrorKind.TimedOut)
                } else {
                    @Expect(match (failure.reason) { case TemporaryFailure => true; case _ => false })
                    if (mode == "dial") {
                        @Expect(failure.localAddress.isNone() && cause.nativeStatus == 111)
                        continue
                    }
                    @Expect(cause.kind == IOErrorKind.UnexpectedEof && cause.transferred == 1)
                }
                println("DNS ${mode} port=${failure.localAddress.getOrThrow().port}")
            }
        } finally { client.close() }
    }
}

private func checkControl(failure: NetworkIOException, socket: LinuxUdpSocket, operation: SocketOperation): Unit {
    let detail = failure.socketFailure.getOrThrow()
    @Expect(detail.stage == SocketFailureStage.Active && detail.operation == operation)
    @Expect(match (failure.phase) { case NetworkPhase.DatagramSend => true; case _ => false })
    let evidence = failure.endpoints.getOrThrow()
    @Expect(evidence.attemptedLocal.isNone() && evidence.attemptedRemote.isNone() && evidence.observedRemote.isNone())
    @Expect(match (evidence.observedLocal) {
        case Some(SocketEndpoint.Internet(bound)) => bound == socket.localAddress && bound.port != 0
        case _ => false
    })
    @Assert(failure.causes.size, 1)
    let original = (failure.causes[0] as IOException) ?? throw IllegalStateException("Missing original control error")
    @Expect(refEq(detail.cause, original))
    @Expect(original.kind == failure.kind && original.nativeStatus == failure.nativeStatus)
    @Expect(original.transferred == 0 && failure.transferred == 0)
}

private func failedMembership(socket: LinuxUdpSocket): Unit {
    let group = IPAddress.tryParse("239.255.0.17").getOrThrow()
    for (_ in 0..2) {
        let failure = @AssertThrows[NetworkIOException](socket.joinMulticastGroup(group, interfaceIndex: 2147483647u32))
        checkControl(failure, socket, SocketOperation.SetOption)
        @Expect(failure.nativeStatus == 19 || failure.nativeStatus == 99)
    }
    let index = UInt32.parse(getVariable("OROS_LOOP_INDEX") ?? throw IllegalStateException("Missing loopback index"))
    socket.joinMulticastGroup(group, interfaceIndex: index)
    let duplicate = @AssertThrows[NetworkIOException](socket.joinMulticastGroup(group, interfaceIndex: index))
    @Expect(duplicate.socketFailure.isNone() && duplicate.endpoints.isNone())
    socket.leaveMulticastGroup(group, interfaceIndex: index)
}

@Test
func udpControlFailureRetainsBindingPrefixAndOriginalCause(): Unit {
    withEvidenceNetwork { net =>
        let loop = IPSocketAddress("127.0.0.1", 0)
        let socket = net.bindUdp(loop)
        try {
            let query = @AssertThrows[NetworkIOException](socket.getOption(UdpSocketOptionName.MulticastInterface))
            checkControl(query, socket, SocketOperation.GetOption)
            @Expect(match (query.code) { case Unsupported => query.nativeStatus == 95; case _ => false })
            socket.configure([UdpSocketSetting.MulticastTtl(1)])
            let failure = @AssertThrows[NetworkIOException](socket.configure([UdpSocketSetting.Broadcast(true),
                UdpSocketSetting.MulticastInterface(2147483647u32), UdpSocketSetting.MulticastTtl(77)]))
            checkControl(failure, socket, SocketOperation.SetOption)
            @Expect(match (failure.code) { case SystemFailure => true; case _ => false })
            @Expect(failure.nativeStatus == 19 || failure.nativeStatus == 99)
            @Expect(socket.getOption(UdpSocketOptionName.Broadcast), 1)
            @Expect(socket.getOption(UdpSocketOptionName.MulticastTtl), 1)
            failedMembership(socket)
            let peer = net.bindUdp(loop)
            try {
                let options = IOOptions().withTimeout(3 * Duration.second, net.clock)
                @Expect(socket.sendTo(peer.localAddress, ByteView([91u8]), options: options), 1)
                let message = peer.receive(4, options: options)
                @Expect(message.datagram.source, socket.localAddress)
                @Expect(message.payload.toArray(), [91u8])
            } finally { peer.close() }
        } finally { socket.close() }
        let stop = CancellationSource()
        stop.cancel()
        for (cancel in [false, true]) {
            let options = if (cancel) { IOOptions(token: stop.token) } else { IOOptions() }
            let error = @AssertThrows[IOException](socket.getOption(UdpSocketOptionName.Broadcast, options: options))
            @Expect(error.kind, if (cancel) { IOErrorKind.Cancelled } else { IOErrorKind.Closed })
            @Expect(!(error is NetworkIOException))
        }
    }
}
