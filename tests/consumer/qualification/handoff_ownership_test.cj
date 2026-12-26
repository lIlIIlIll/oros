/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/transport/lifecycle_test.cj. Fail the call at the existing
 * handoff barrier. The only release authority is the original network engine. */
package oros_resolver_example

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOOptions, readExactDirect, writeAllDirect}
import oros.net.TcpConnection
import oros.time.{ClockDomain, MonotonicInstant}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxTcpListener, armConnectHandOffForQualification,
    armAcceptHandOffForQualification, awaitAcceptHandOffForQualification, awaitConnectHandOffForQualification,
    disarmHandOffStagesForQualification, handOffBeforeAdoptForQualification, handOffAdoptedBeforeCommitForQualification,
    handOffAbandonsForQualification, refuseNetworkStorageForQualification, releaseAcceptHandOffForQualification,
    releaseConnectHandOffForQualification}
import std.net.IPSocketAddress
import std.unittest.*
import std.unittest.testmacro.*

private func storageRefusal(): OutOfMemoryError {
    try {
        let size = Array<Byte>(Int64.Max, repeat: 0).size
        throw IllegalStateException("Unexpected allocation: ${size}")
    } catch (error: OutOfMemoryError) { error }
}

private func requireFailedAcquisition(open: () -> TcpConnection, fault: ?OutOfMemoryError): Unit {
    let attempt = { =>
        let escaped = open()
        escaped.views.direct.abort()
        throw IllegalStateException("A failed acquisition published a stream")
    }
    if (let Some(original) <- fault) {
        let actual = @AssertThrows[OutOfMemoryError](attempt())
        @Expect(refEq(actual, original))
    } else {
        expectIO(IOErrorKind.Cancelled, 0, attempt)
    }
}

private func stopAtHandoff(net: LinuxNetworkEngine, listener: LinuxTcpListener, accepting: Bool,
    stage: Int32, fault: ?OutOfMemoryError): Unit {
    let stop = CancellationSource()
    let options = IOOptions(token: stop.token).withTimeout(10 * Duration.second, net.clock)
    let plain = IOOptions().withTimeout(10 * Duration.second, net.clock)
    let before = handOffAbandonsForQualification()
    if (accepting) { armAcceptHandOffForQualification(stage) } else { armConnectHandOffForQualification(stage) }
    try {
        let held = spawnScoped { requireFailedAcquisition({ =>
            if (accepting) { listener.accept(options: options) } else { net.connect(listener.localAddress, options: options) }
        }, fault) }
        let peer = if (accepting) { net.connect(listener.localAddress, options: plain) } else { listener.accept(options: plain) }
        try {
            if (accepting) { awaitAcceptHandOffForQualification(stage) } else { awaitConnectHandOffForQualification(stage) }
            @Assert(held.tryAwait().isNone())
            if (let Some(error) <- fault) { refuseNetworkStorageForQualification("handoff", error) }
            else { stop.cancel() }
            if (accepting) { releaseAcceptHandOffForQualification(stage) } else { releaseConnectHandOffForQualification(stage) }
            held.await()
            let observed = [73u8]
            @Expect(peer.views.direct.reader.getOrThrow().read(observed, options: plain), 0)
            @Expect(observed[0], 73u8)
            let after = handOffAbandonsForQualification()
            let raw = stage == handOffBeforeAdoptForQualification()
            @Expect(after[0] - before[0], if (raw) { 1i64 } else { 0i64 })
            @Expect(after[1] - before[1], if (raw) { 0i64 } else { 1i64 })
        } finally { peer.views.direct.abort() }
    } finally { disarmHandOffStagesForQualification() }
}

private func verifyStillDuplex(net: LinuxNetworkEngine, listener: LinuxTcpListener): Unit {
    let due = MonotonicInstant(net.clock.now().toMonoTime(), domain: ClockDomain())
    let wrong = IOOptions(deadline: Some(due))
    let options = IOOptions().withTimeout(5 * Duration.second, net.clock)
    let _ = @AssertThrows[IllegalArgumentException](net.connect(listener.localAddress, options: wrong))
    let _ = @AssertThrows[IllegalArgumentException](listener.accept(options: wrong))
    let client = net.connect(listener.localAddress, options: options)
    try {
        let server = listener.accept(options: options)
        try {
            for ((from, to) in [(client, server), (server, client)]) {
                let views = from.views.direct
                let _ = @AssertThrows[IllegalArgumentException](views.close(options: wrong))
                let _ = @AssertThrows[IllegalArgumentException](from.readShutdown.getOrThrow().shutdownRead(options: wrong))
                let _ = @AssertThrows[IllegalArgumentException](views.writer.getOrThrow().shutdownWrite(options: wrong))
                @Expect(!views.isClosed())
                writeAllDirect(views.writer.getOrThrow(), ByteView("ok"), options: options)
                let bytes = [0u8, 0u8]
                readExactDirect(to.views.direct.reader.getOrThrow(), bytes, options: options)
                @Expect(bytes, "ok".toArray())
            }
        } finally { server.views.direct.abort() }
    } finally { client.views.direct.abort() }
}

@Test
func failedHandoffsRetireOnlyTheCurrentOwnerAndLeaveAdmissionReusable(): Unit {
    let streams = LinuxStreamEngine()
    try {
        // One listener and both sides of the transfer must coexist.
        let net = LinuxNetworkEngine(streams: streams, requestCapacity: 3)
        try { spawnScoped { checkHandoffFailures(net) }.await() } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func checkHandoffFailures(net: LinuxNetworkEngine): Unit {
    let loop = IPSocketAddress("127.0.0.1", 0)
    let error = storageRefusal()
    refuseNetworkStorageForQualification("endpoint", error)
    @Expect(refEq(@AssertThrows[OutOfMemoryError](net.listen(loop)), error))
    let listener = net.listen(loop)
    try {
        for (accepting in [true, false]) {
            refuseNetworkStorageForQualification("stage", error)
            requireFailedAcquisition({ =>
                if (accepting) { listener.accept(options: IOOptions()) }
                else { net.connect(listener.localAddress, options: IOOptions()) }
            }, Some(error))
            for (stage in [handOffBeforeAdoptForQualification(), handOffAdoptedBeforeCommitForQualification()]) {
                stopAtHandoff(net, listener, accepting, stage, Some(error))
                stopAtHandoff(net, listener, accepting, stage, None)
                verifyStillDuplex(net, listener)
            }
        }
    } finally { listener.close() }
}
