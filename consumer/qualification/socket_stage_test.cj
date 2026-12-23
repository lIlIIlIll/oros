/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/transport_stdnet/m9_002_option_execution_test.cj and
 * src/net/m9_002_socket_option_test.cj. All fds stay with the real engine. */
package oros_resolver_example

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase, SocketEndpoint, SocketFailureStage,
    SocketOperation, TcpListenOptions, TcpListenerOptionName, TcpSocketOptions, TcpStreamOptionName, TcpStreamSetting, UdpBindOptions,
    UdpSocketOptionName, UdpSocketSetting}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxTcpListener, onNextEndpointFenceForQualification}
import std.net.IPSocketAddress
import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

// The isolated TU observes one generation at a time and exports scalars only.
foreign {
    func ol_stage_arm(mode: Int32, position: Int32): Unit
    func ol_stage_finish(): Int32
    func ol_test_control_arm(): Int32
    func ol_test_control_await(): Int32
    func ol_test_control_release(): Int32
}

private const SetStage = 1i32
private const AcceptStage = 2i32
private const ConnectStage = 3i32
private const BindStage = 4i32
private const PauseAcceptStage = 5i32
private const CreateStage = 6i32
private const UnsupportedStage = 7i32
private const ChildStage = 8i32
private const TimeoutStage = 9i32
private const LocalStage = 10i32
private const SendStage = 11i32
private const ReceiveStage = 12i32

private func optionEngine(run: (LinuxNetworkEngine) -> Unit): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 3)
        try { spawnScoped { run(net) }.await() } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func refusal(mode: Int32, position: Int32, call: () -> Unit): NetworkIOException {
    unsafe { ol_stage_arm(mode, position) }
    let failure = @AssertThrows[NetworkIOException](call())
    @Assert(unsafe { ol_stage_finish() }, 1)
    @Expect(failure.kind == IOErrorKind.Other && failure.nativeStatus == 5 && failure.transferred == 0)
    @Expect(match (failure.code) { case SystemFailure => true; case _ => false })
    @Assert(failure.causes.size, 1)
    let cause = (failure.causes[0] as IOException) ?? throw IllegalStateException("Missing acquisition error")
    @Expect(cause.nativeStatus == 5 && cause.transferred == 0 && cause.kind == failure.kind)
    failure
}

private func expectSite(error: NetworkIOException, stage: SocketFailureStage, operation: SocketOperation): Unit {
    let detail = error.socketFailure.getOrThrow()
    @Expect(detail.stage, stage)
    @Expect(detail.operation, operation)
    @Expect(refEq(detail.cause, error.causes[0]) && detail.cause.nativeStatus == error.nativeStatus)
}

private func configured(failure: NetworkIOException): Unit {
    expectSite(failure, SocketFailureStage.Configuration, SocketOperation.SetOption)
    @Expect(failure.endpoints.isNone())
}

private func profile(): TcpSocketOptions {
    TcpSocketOptions(noDelay: false, keepAlive: true, receiveBufferBytes: Some(4096), sendBufferBytes: Some(4096))
}

private func bindTrials(net: LinuxNetworkEngine, ipv6: Bool): Unit {
    let address = IPSocketAddress(if (ipv6) { "::1" } else { "127.0.0.1" }, 0)
    let only = if (ipv6) { Some(true) } else { None<Bool> }
    let tcp = TcpListenOptions(ipv6Only: only, receiveBufferBytes: Some(4096), sendBufferBytes: Some(4096))
    let udp = UdpBindOptions(ipv6Only: only, receiveBufferBytes: Some(4096), sendBufferBytes: Some(4096))
    let listen = { => net.listen(address, tcp).close() }
    let datagram = { => net.bindUdp(address, configuration: udp).close() }
    let last = if (ipv6) { 5 } else { 4 }
    for (index in 1..=last) {
        let a = refusal(SetStage, Int32(index), listen)
        let b = refusal(SetStage, Int32(index), datagram)
        configured(a)
        configured(b)
        @Expect(match ((a.phase, b.phase)) { case (ServerAccept, AddressSelection) => true; case _ => false })
    }
    for (start in [listen, datagram, { => net.listen(address).close() }, { => net.bindDatagram(address).close() }]) {
        let failed = refusal(BindStage, 1, start)
        expectSite(failed, SocketFailureStage.Binding, SocketOperation.Bind)
        let facts = failed.endpoints.getOrThrow()
        @Expect(match (facts.attemptedLocal) { case Some(SocketEndpoint.Internet(value)) => value == address; case _ => false })
        @Expect(facts.attemptedRemote.isNone() && facts.observedLocal.isNone() && facts.observedRemote.isNone())
        start()
    }
}

@Test
func eachFactoryOptionFailureRetiresExactlyOneUnpublishedSocket(): Unit {
    optionEngine { net =>
        bindTrials(net, false)
        bindTrials(net, true)
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        try {
            let address = listener.localAddress
            for (index in 1..=7) {
                let failure = refusal(SetStage, Int32(index), { =>
                    net.connect(address, profile(), options: IOOptions()).views.direct.abort()
                })
                configured(failure)
                @Expect(match (failure.phase) { case TcpConnect => true; case _ => false })
            }
            let failed = refusal(ConnectStage, 1, { => net.connect(address, options: IOOptions()).views.direct.abort() })
            expectSite(failed, SocketFailureStage.Connecting, SocketOperation.Connect)
            @Expect(match (failed.endpoints.getOrThrow().attemptedRemote) {
                case Some(SocketEndpoint.Internet(peer)) => peer == address
                case _ => false
            })
            exchangeStageByte(net, listener, false)
        } finally { listener.close() }
    }
}

private func exchangeStageByte(net: LinuxNetworkEngine, listener: LinuxTcpListener, checkSettings: Bool): Unit {
    let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
    let client = net.connect(listener.localAddress, profile(), options: options)
    try {
        let accepted = listener.accept(options: options)
        try {
            if (checkSettings) {
                let settings = accepted.socketOptions.getOrThrow()
                @Expect(settings.get(TcpStreamOptionName.NoDelay), 0)
                @Expect(settings.get(TcpStreamOptionName.KeepAlive), 1)
            }
            let controls = client.socketOptions.getOrThrow()
            controls.configure([TcpStreamSetting.ReceiveBuffer(4096), TcpStreamSetting.SendBuffer(4096)])
            @Expect(controls.get(TcpStreamOptionName.ReceiveBuffer) > 4096)
            @Expect(controls.get(TcpStreamOptionName.SendBuffer) > 4096)
            writeAllDirect(client.views.direct.writer.getOrThrow(), ByteView([31u8]), options: options)
            let byte = [0u8]
            readExactDirect(accepted.views.direct.reader.getOrThrow(), byte, options: options)
            @Expect(byte[0], 31u8)
        } finally { accepted.views.direct.abort() }
    } finally { client.views.direct.abort() }
}

@Test
func acceptedOptionFailureClosesOnlyTheNewSocketAndPreservesThePolicy(): Unit {
    optionEngine { net =>
        let profiles = [profile()]
        let settings = TcpListenOptions(reuseAddress: false, reusePort: false, accepted: Some(profiles[0]))
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0), settings)
        profiles[0] = TcpSocketOptions(noDelay: true, keepAlive: false)
        try {
            @Expect(listener.getOption(TcpListenerOptionName.ReuseAddress), 0)
            @Expect(listener.getOption(TcpListenerOptionName.ReusePort), 0)
            let accept = { => listener.accept(options: IOOptions()).views.direct.abort() }
            let failed = refusal(AcceptStage, 1, accept)
            expectSite(failed, SocketFailureStage.Accepting, SocketOperation.Accept)
            @Expect(failed.endpoints.isNone())
            for (index in 1..=7) {
                let client = net.connect(listener.localAddress, options: IOOptions())
                try {
                    let error = refusal(SetStage, Int32(index), accept)
                    expectSite(error, SocketFailureStage.Accepting, SocketOperation.SetOption)
                    @Expect(error.endpoints.isNone())
                    @Expect(match (error.phase) { case ServerAccept => true; case _ => false })
                    @Expect(client.views.direct.reader.getOrThrow().read([0u8], options: IOOptions()), 0)
                } finally { client.views.direct.abort() }
                exchangeStageByte(net, listener, true)
            }
        } finally { listener.close() }
    }
}

private func injected(mode: Int32, errno: Int32, run: () -> Unit): NetworkIOException {
    unsafe { ol_stage_arm(mode, 1) }
    let error = @AssertThrows[NetworkIOException](run())
    @Assert(unsafe { ol_stage_finish() }, 1)
    @Expect(error.nativeStatus == errno && error.transferred == 0)
    error
}

@Test
func creationAndAddressFailuresReturnEveryUnpublishedDescriptor(): Unit {
    optionEngine { net =>
        let loop = IPSocketAddress("127.0.0.1", 0)
        let open = { => net.listen(loop).close() }
        let creation = injected(CreateStage, 24, open)
        expectSite(creation, SocketFailureStage.Creation, SocketOperation.Create)
        @Expect(match (creation.code) { case ResourceExhausted => true; case _ => false })
        let setup = injected(UnsupportedStage, 95, { => net.listen(loop, TcpListenOptions()).close() })
        configured(setup)
        @Expect(match (setup.code) { case Unsupported => true; case _ => false })
        expectSite(refusal(LocalStage, 1, open), SocketFailureStage.Listening, SocketOperation.GetLocalAddress)
        let datagram = { => net.bindDatagram(loop).close() }
        expectSite(refusal(LocalStage, 1, datagram), SocketFailureStage.Binding, SocketOperation.GetLocalAddress)
        open()
        datagram()
    }
}

@Test
func timedOutConnectAndInvalidAcceptedOptionHaveDifferentOwners(): Unit {
    optionEngine { net =>
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0), TcpListenOptions(accepted: Some(profile())))
        try {
            let open = { => net.connect(listener.localAddress, options: IOOptions()).views.direct.abort() }
            let timeout = injected(TimeoutStage, 110, open)
            expectSite(timeout, SocketFailureStage.Connecting, SocketOperation.Connect)
            @Expect(match (timeout.code) { case TimedOut => true; case _ => false })
            let client = net.connect(listener.localAddress, options: IOOptions())
            try {
                let child = injected(ChildStage, 22, { => listener.accept(options: IOOptions()).views.direct.abort() })
                expectSite(child, SocketFailureStage.Accepting, SocketOperation.SetOption)
                @Expect(match (child.code) { case InvalidArgument => true; case _ => false })
                @Expect(client.views.direct.reader.getOrThrow().read([0u8], options: IOOptions()), 0)
            } finally { client.views.direct.abort() }
            exchangeStageByte(net, listener, true)
        } finally { listener.close() }
    }
}

@Test
func activeDatagramErrorsDistinguishSendAndReceiveAndRemainUsable(): Unit {
    optionEngine { net =>
        let udp = net.bindUdp(IPSocketAddress("127.0.0.1", 0))
        try {
            let send = { => udp.sendTo(udp.localAddress, ByteView("x")); () }
            let failure = injected(SendStage, 104, send)
            expectSite(failure, SocketFailureStage.Active, SocketOperation.Send)
            @Expect(match (failure.code) { case ConnectionReset => true; case _ => false })
            @Expect(match (failure.endpoints.getOrThrow().attemptedRemote) {
                case Some(SocketEndpoint.Internet(address)) => address == udp.localAddress
                case _ => false
            })
            send()
            let read = injected(ReceiveStage, 104, { => udp.receive(1); () })
            expectSite(read, SocketFailureStage.Active, SocketOperation.Receive)
            @Expect(read.endpoints.getOrThrow().observedRemote.isNone())
            @Expect(udp.receive(1).payload.toArray(), "x".toArray())
        } finally { udp.close() }
    }
}

@Test
func listenerFenceDuringAcceptedConfigurationPreventsPublication(): Unit {
    optionEngine { net =>
        let settings = TcpListenOptions(accepted: Some(profile()))
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0), settings)
        let client = net.connect(listener.localAddress, options: IOOptions())
        try {
            @Assert(unsafe { ol_test_control_arm() }, 0)
            unsafe { ol_stage_arm(PauseAcceptStage, 1) }
            let pending = spawnScoped {
                expectIO(IOErrorKind.Closed, 0, { => listener.accept(options: IOOptions()).views.direct.abort() })
            }
            let closing = try {
                @Assert(unsafe { ol_test_control_await() }, 0)
                let fenced = SyncCounter(1)
                onNextEndpointFenceForQualification({ => fenced.dec() })
                let task = spawnScoped { listener.close() }
                fenced.waitUntilZero(timeout: 5 * Duration.second)
                @Expect(task.tryAwait().isNone() && pending.tryAwait().isNone())
                task
            } finally { @Assert(unsafe { ol_test_control_release() }, 0) }
            pending.await()
            closing.await()
            @Expect(unsafe { ol_stage_finish() }, 1)
            let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
            @Expect(client.views.direct.reader.getOrThrow().read([0u8], options: options), 0)
        } finally { try { client.views.direct.abort() } finally { listener.close() } }
    }
}

@Test
func udpWrongFamilyBatchCannotApplyItsFirstSetting(): Unit {
    optionEngine { net =>
        let udp = net.bindUdp(IPSocketAddress("127.0.0.1", 0))
        try {
            let failure = @AssertThrows[NetworkIOException](udp.configure([
                UdpSocketSetting.Broadcast(true), UdpSocketSetting.MulticastHopLimit(1)]))
            @Expect(match (failure.code) { case Unsupported => true; case _ => false })
            @Expect(failure.socketFailure.isNone() && failure.nativeStatus == 0)
            @Expect(udp.getOption(UdpSocketOptionName.Broadcast), 0)
        } finally { udp.close() }
    }
}

@Test
func cancellationBeforeLateOptionFailureKeepsOnlyTheNativeDiagnostic(): Unit {
    optionEngine { net =>
        let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
        try {
            let source = CancellationSource()
            @Assert(unsafe { ol_test_control_arm() }, 0)
            unsafe { ol_stage_arm(SetStage, 1) }
            let task = spawnScoped {
                @AssertThrows[IOException](net.connect(listener.localAddress, profile(),
                    options: IOOptions(token: source.token)).views.direct.abort())
            }
            try {
                @Assert(unsafe { ol_test_control_await() }, 0)
                source.cancel()
            } finally { @Assert(unsafe { ol_test_control_release() }, 0) }
            let error = task.await()
            @Expect(error.kind == IOErrorKind.Cancelled && error.transferred == 0 && error.nativeStatus == 5)
            @Expect(!(error is NetworkIOException))
            @Assert(unsafe { ol_stage_finish() }, 1)
            exchangeStageByte(net, listener, false)
        } finally { listener.close() }
    }
}
