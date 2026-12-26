/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/net/package_test.cj (Apache-2.0). The provider completes through the host;
 * an exception escaping dispatch would itself violate the provider contract. */
package oros.net

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{Admission, AdmittedRequest, AttachedProvider, AttachedTcpReadShutdown, AttachedTcpStreamOptions,
    CallContext, CapabilitySet, Completion, EngineLimits, IOErrorKind, IOException, IOOptions, OperationRequest,
    ProviderBinding, ProviderEngine, ProviderHost, ProviderTcpOption, ProviderTcpSetting, readExactDirect, writeAllDirect}
import oros.testing.ManualClock
import std.net.IPSocketAddress
import std.sync.AtomicInt64
import std.unittest.*
import std.unittest.testmacro.*

private class TcpFailureBinding <: ProviderBinding & AttachedTcpStreamOptions & AttachedTcpReadShutdown {
    private var host: ?ProviderHost = None
    let calls = AtomicInt64(0)
    let closes = AtomicInt64(0)
    let shutdowns = AtomicInt64(0)
    TcpFailureBinding(let failure: Exception, private let terminal: Bool) {}

    public func attach(owner: ProviderHost): AttachedProvider {
        host = Some(owner)
        this
    }

    public func invoke(request: AdmittedRequest): Unit {
        let result = if (let OperationRequest.Close <- request.request) {
            closes.fetchAdd(1)
            if (terminal) { Completion(0, raised: Some(failure)) } else { Completion(0) }
        } else {
            calls.fetchAdd(1)
            Completion(0, raised: Some(failure))
        }
        host.getOrThrow().publish(request.admission, result, true)
    }

    public func invokeShutdownRead(_: Admission, _: CallContext, _: Int64): Unit {
        calls.fetchAdd(1)
        throw failure
    }

    public func invokeTcpOptionQuery(request: AdmittedRequest, _: ProviderTcpOption): Unit { invoke(request) }
    public func invokeTcpOptionBatch(request: AdmittedRequest, _: Array<ProviderTcpSetting>): Unit { invoke(request) }
    public func shutdown(): Unit { host = None; shutdowns.fetchAdd(1); () }
}

private func withTcpFailure(binding: TcpFailureBinding, run: (TcpConnection) -> Unit): Unit {
    let engine = ProviderEngine(EngineLimits(8192, 4, 1), ManualClock())
    try {
        let views = engine.bindTcpStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 16, 4096))
        let connection = TcpConnection(IPSocketAddress("192.0.2.10", 41001), IPSocketAddress("192.0.2.11", 41002), views)
        spawnScoped {
            try { run(connection) } finally { views.direct.abort() }
            views.direct.close()
            @Expect(views.direct.isClosed() && binding.closes.load() == 1 && binding.shutdowns.load() == 1)
        }.await()
    } finally { engine.shutdown() }
}

@Test
func exactTcpReadKeepsProviderEvidenceSeparateFromDeliverySnapshots(): Unit {
    let bytes = [0u8, 0xffu8, 0x2fu8, 0u8, 0x41u8]
    let peer = UnixEndpoint.abstractName(ByteView(bytes))
    bytes[1] = 1
    let original = IllegalStateException("Original read failure")
    let facts = SocketEndpointEvidence(observedRemote: Some(SocketEndpoint.Unix(peer)))
    let supplied = NetworkIOException((NetworkPhase.TcpRead, NetworkErrorCode.ConnectionReset), IOErrorKind.Other,
        0, Some(facts), nativeStatus: 104, causes: [original])
    withTcpFailure(TcpFailureBinding(supplied, false)) { connection =>
        let input = [85u8]
        let failed = @AssertThrows[NetworkIOException](readExactDirect(connection.views.direct.reader.getOrThrow(), input))
        @Expect(refEq(supplied, failed) && input[0] == 85 && !connection.views.direct.isClosed())
        connection.views.direct.abort()
        let detail = connection.failure(SocketOperation.Receive, failed)
        @Expect(refEq(detail.cause, supplied) && refEq(failed.causes[0], original) && failed.nativeStatus == 104)
        @Expect(match ((failed.phase, failed.code)) { case (TcpRead, ConnectionReset) => true; case _ => false })
        @Expect(match (failed.endpoints.getOrThrow().observedRemote) {
            case Some(SocketEndpoint.Unix(value)) => value.name.toArray() == [0u8, 0xffu8, 0x2fu8, 0u8, 0x41u8]
            case _ => false
        })
        let captured = detail.endpoints.getOrThrow()
        @Expect(match ((captured.observedLocal, captured.observedRemote)) {
            case (Some(SocketEndpoint.Internet(local)), Some(SocketEndpoint.Internet(remote))) =>
                local == connection.localAddress && remote == connection.remoteAddress
            case _ => false
        })
    }
}

@Test
func tcpIoFailuresRetainOriginalCauseAndDoNotTakeCloseOwnership(): Unit {
    let original = IOException(IOErrorKind.Faulted, 0, nativeStatus: 5)
    let binding = TcpFailureBinding(original, false)
    withTcpFailure(binding) { connection =>
        let direct = connection.views.direct
        let read = @AssertThrows[IOException](direct.reader.getOrThrow().read([0u8], options: IOOptions()))
        let write = @AssertThrows[IOException](direct.writer.getOrThrow().write(ByteView("x"), options: IOOptions()))
        @Expect(refEq(connection.failure(SocketOperation.Receive, read).cause, original))
        @Expect(refEq(connection.failure(SocketOperation.Send, write).cause, original))
        @Expect(binding.calls.load() == 2 && binding.closes.load() == 0 && !direct.isClosed())
    }
    withTcpFailure(TcpFailureBinding(original, true)) { connection =>
        let end = connection.views.async.close()
        let failure = @AssertThrows[IOException](end.await())
        @Expect(failure.kind == IOErrorKind.Faulted && failure.nativeStatus == 5 && refEq(failure.causes[0], original))
        let detail = connection.failure(SocketOperation.Close, failure)
        @Expect(detail.stage == SocketFailureStage.Closing && refEq(detail.cause, failure))
        @Expect(refEq(failure, @AssertThrows[IOException](end.await())))
    }
}

@Test
func tcpProgramFailuresAreNotRelabelledAsRetryableIo(): Unit {
    let original = IllegalStateException("Provider program failure")
    let binding = TcpFailureBinding(original, false)
    withTcpFailure(binding) { connection =>
        let stream = connection.views.direct
        let input = stream.reader.getOrThrow()
        let output = stream.writer.getOrThrow()
        let calls: Array<() -> Unit> = [
            { => input.read([0u8], options: IOOptions()); () },
            { => readExactDirect(input, [0u8]) },
            { => output.write(ByteView("x"), options: IOOptions()); () },
            { => writeAllDirect(output, ByteView("x")) },
            { => connection.readShutdown.getOrThrow().shutdownRead() },
            { => connection.socketOptions.getOrThrow().get(TcpStreamOptionName.NoDelay); () },
            { => connection.socketOptions.getOrThrow().configure([TcpStreamSetting.NoDelay(true)]) }
        ]
        for (call in calls) {
            let failure = @AssertThrows[IllegalStateException](call())
            @Expect(refEq(failure, original) && !stream.isClosed())
        }
        @Expect(binding.calls.load(), calls.size)
    }
    for (abort in [false, true]) {
        withTcpFailure(TcpFailureBinding(original, true)) { connection =>
            let stream = connection.views.async
            let end = if (abort) { stream.abort() } else { stream.close() }
            @Expect(refEq(@AssertThrows[IllegalStateException](end.await()), original))
            @Expect(connection.views.direct.isClosed() && !connection.views.direct.endpointRetirementConfirmed())
            stream.close().await()
            stream.abort().await()
            @Expect(refEq(@AssertThrows[IllegalStateException](end.await()), original))
        }
    }
}
