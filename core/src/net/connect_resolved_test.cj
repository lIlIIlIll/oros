package oros.net

@When[test]
import oros.concurrent.CancellationSource
@When[test]
import oros.io.{DirectChainReader, DirectReader, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.unittest.testmacro.*

@When[test]
private class AddressTestPeer <: TcpDialer & Resolver & DirectReader {
    let timer: Clock
    var resolves: Int64 = 0
    var connects: Int64 = 0
    let attempt: (Int64, IOOptions) -> TcpConnection

    init(timer: Clock, attempt: (Int64, IOOptions) -> TcpConnection) {
        this.timer = timer
        this.attempt = attempt
    }
    public prop clock: Clock { get() { timer } }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        connects++
        attempt(connects, options)
    }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 { throw IllegalStateException("Unexpected read") }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        resolves++
        [IPSocketAddress("192.0.2.9", port)]
    }
}

@When[test]
@Test
class ConnectResolvedTest {
    @TestCase
    func noLaterAttemptDiscardsOrRetriesAStopFailure(): Unit {
        let a = IPSocketAddress("192.0.2.1", 80)
        let b = IPSocketAddress("192.0.2.2", 80)
        let first = IOException(IOErrorKind.Other, 0, nativeStatus: 5)
        let second = IOException(IOErrorKind.Other, 0, nativeStatus: 7)
        for (terminal in [IOErrorKind.Cancelled, IOErrorKind.Closed, IOErrorKind.TimedOut, IOErrorKind.Other]) {
            let last = IOException(terminal, 3, nativeStatus: 23)
            let peer = AddressTestPeer(ManualClock(), { n, _ =>
                if (n == 1) { throw first }
                if (n == 2) { throw second }
                throw last
            })
            let single = @AssertThrows[IOException](connectResolved(peer, [a]))
            @Expect(refEq(single, first))
            peer.connects = 0
            let endpoints = if (terminal == IOErrorKind.Other) { [a, b, a] } else { [a, b, a, b] }
            let err = @AssertThrows[IOException](connectResolved(peer, endpoints))
            @Expect(peer.connects, 3)
            @Expect(err.kind == terminal)
            @Expect(err.transferred, 3)
            @Expect(err.nativeStatus, 23)
            let causes = err.causes
            @Assert(causes.size, 3)
            @Expect(refEq(causes[0], last) && refEq(causes[1], first) && refEq(causes[2], second))
        }
    }

    @TestCase
    func cancellationBeforeAndBetweenAttemptsStopsAtAdmission(): Unit {
        let stop = CancellationSource()
        let first = IOException(IOErrorKind.Other, 0)
        let peer = AddressTestPeer(ManualClock(), { _, child =>
            stop.cancel()
            if (!child.token.isCancellationRequested) { throw IllegalStateException("Original token lost") }
            throw first
        })
        let ep = IPSocketAddress("192.0.2.3", 443)
        let options = IOOptions(token: stop.token)
        let caps = NetworkTimeoutPolicy(tcpConnect: Some(Duration.second))
        let err = @AssertThrows[IOException](connectResolved(peer, [ep, ep], options: options, timeouts: caps))
        @Expect(err.kind == IOErrorKind.Cancelled && err.transferred == 0)
        @Expect(refEq(err.causes[1], first))
        let next = @AssertThrows[IOException](connectResolved(peer, [ep], options: options))
        @Expect(next.kind == IOErrorKind.Cancelled && next.causes.isEmpty())
        @Expect(peer.connects, 1)
    }

    @TestCase
    func everyMemberChecksExistingAndNewStageDeadlineBeforeIo(): Unit {
        let first = ManualClock()
        let other = ManualClock()
        let unused: (Int64, IOOptions) -> TcpConnection = { _, _ => throw IllegalStateException("Unexpected dial") }
        let inputs: Array<DirectReader> = [AddressTestPeer(first, unused), AddressTestPeer(other, unused)]
        let peer = AddressTestPeer(DirectChainReader<DirectReader>(inputs).clock, unused)
        let ep = IPSocketAddress("192.0.2.4", 443)
        let caps = NetworkTimeoutPolicy(dns: Some(Duration.second), tcpConnect: Some(Duration.second))
        for (opts in [IOOptions(), IOOptions(deadline: Some(first.now() + Duration.hour))]) {
            @AssertThrows[IllegalArgumentException](connectResolved(peer, [ep], options: opts, timeouts: caps))
            @AssertThrows[IllegalArgumentException](resolveEndpoints("service.example.test", 443, Some(peer), caps, options: opts))
            @Expect(resolveEndpoints("192.0.2.4", 443, Some(peer), caps, options: opts)[0] == ep)
        }
        let empty = @AssertThrows[IOException](connectResolved(peer, [], timeouts: caps))
        @Expect(empty.kind == IOErrorKind.Other)
        @Expect(peer.resolves == 0 && peer.connects == 0)
    }
}
