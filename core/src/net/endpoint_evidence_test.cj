package oros.net

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.io.{IOErrorKind, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.unittest.testmacro.*

@When[test]
private class EndpointEvidenceDialer <: TcpDialer {
    let first = IPSocketAddress("192.0.2.9", 480)
    let last = IPSocketAddress("2001:db8::1", 443)
    let local = IPSocketAddress("192.0.2.20", 32001)
    let firstFailure: NetworkIOException
    let lastFailure: NetworkIOException
    private let time = ManualClock()

    init() {
        firstFailure = dialEvidenceFailure(first, observedLocal: Some(local))
        lastFailure = dialEvidenceFailure(last)
    }

    public prop clock: Clock { get() { time } }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        if (peer == first) { throw firstFailure }
        if (peer == last) { throw lastFailure }
        throw IllegalArgumentException("unexpected evidence test endpoint")
    }
}

@When[test]
private func dialEvidenceFailure(peer: IPSocketAddress, observedLocal!: ?IPSocketAddress = None): NetworkIOException {
    let endpoints = SocketEndpointEvidence(attemptedRemote: Some(SocketEndpoint.Internet(peer)),
        observedLocal: observedLocal.map { value => SocketEndpoint.Internet(value) })
    NetworkIOException((NetworkPhase.TcpConnect, NetworkErrorCode.ConnectRefused), IOErrorKind.Other, 0,
        Some(endpoints), nativeStatus: 111)
}

@When[test]
@Test
class EndpointEvidenceTest {
    @TestCase
    func caughtExceptionRetainsExactUnixEndpointBytesAndOriginalCause(): Unit {
        let path: Array<Byte> = [b'.', b'/', 0xfe, b'p']
        let name: Array<Byte> = [0, 0xff, b'/', 0, b'k', 0]
        let local = UnixEndpoint.pathname(ByteView(path))
        let peer = UnixEndpoint.abstractName(ByteView(name))
        let original = IllegalStateException("the native source error")
        let locations = SocketEndpointEvidence(attemptedRemote: Some(SocketEndpoint.Unix(peer)),
            observedLocal: Some(SocketEndpoint.Unix(local)))
        let failure = NetworkIOException((NetworkPhase.UnixSocket, NetworkErrorCode.SystemFailure), IOErrorKind.Other,
            0, Some(locations), nativeStatus: 98, causes: [original])
        path[2] = 0
        name[1] = 0
        let caught = @AssertThrows[NetworkIOException]({ => throw failure }())
        @Expect(caught.nativeStatus, 98)
        @Expect(caught.transferred, 0)
        @Expect(refEq(caught.causes[0], original))
        let retained = caught.endpoints.getOrThrow()
        match ((retained.observedLocal, retained.attemptedRemote)) {
            case (Some(SocketEndpoint.Unix(pathname)), Some(SocketEndpoint.Unix(abstractPeer))) =>
                @Expect(pathname == UnixEndpoint.pathname(ByteView([b'.', b'/', 0xfeu8, b'p'])))
                let mutableName = abstractPeer.name.toArray()
                mutableName[5] = b'x'
                @Expect(abstractPeer == UnixEndpoint.abstractName(ByteView([0u8, 0xff, b'/', 0, b'k', 0])))
            case _ => @Fail("caught error lost either Unix address")
        }
        @Expect(retained.observedRemote.isNone() && retained.attemptedLocal.isNone())
    }

    @TestCase
    func localOnlyEvidenceAndOldConstructorDoNotInventAPlaceOrErrno(): Unit {
        let old = NetworkIOException(NetworkPhase.TcpRead, NetworkErrorCode.SystemFailure, IOErrorKind.Other, 0)
        @Expect(old.endpoints.isNone() && old.nativeStatus == 0)
        let actual = IPSocketAddress("127.0.0.1", 32100)
        let local = SocketEndpointEvidence(observedLocal: Some(SocketEndpoint.Internet(actual)))
        let failure = NetworkIOException((NetworkPhase.TcpRead, NetworkErrorCode.SystemFailure), IOErrorKind.Other,
            0, Some(local), causes: [old])
        let recorded = failure.endpoints.getOrThrow()
        @Expect(failure.nativeStatus == 0 && refEq(failure.causes[0], old))
        @Expect(recorded.attemptedLocal.isNone() && recorded.attemptedRemote.isNone() && recorded.observedRemote.isNone())
        @Expect(match (recorded.observedLocal) { case Some(SocketEndpoint.Internet(value)) => value == actual; case _ => false })
    }

    @TestCase
    func anOrderedDialExposesOnlyTheLastFailureCoordinatesAndKeepsBothCauses(): Unit {
        let dialer = EndpointEvidenceDialer()
        let single = @AssertThrows[NetworkIOException](connectResolved(dialer, [dialer.first]))
        @Expect(refEq(single, dialer.firstFailure))
        let aggregate = @AssertThrows[NetworkIOException](connectResolved(dialer, [dialer.first, dialer.last]))
        let endpoints = aggregate.endpoints.getOrThrow()
        @Expect(endpoints.observedLocal.isNone() && endpoints.observedRemote.isNone())
        @Expect(match (endpoints.attemptedRemote) {
            case Some(SocketEndpoint.Internet(peer)) => peer == dialer.last
            case _ => false
        })
        @Assert(aggregate.causes.size, 2)
        @Expect(refEq(aggregate.causes[0], dialer.lastFailure) && refEq(aggregate.causes[1], dialer.firstFailure))
    }
}
