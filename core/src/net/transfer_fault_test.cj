/* Adapted from Wirestack src/internal/transport/{network_error,scripted_transport}_test.cj
 * at d496a242 (Apache-2.0). The testing package itself remains protocol-neutral. */
package oros.net

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.io.{IOErrorKind, IOException}
@When[test]
import oros.testing.{MemoryDuplex, TransferStep}
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
func injectedNetworkErrorsPreservePhaseAndIdentityAcrossThePipeBoundary(): Unit {
    spawnScoped {
        let peer = IPSocketAddress("192.0.2.1", 443)
        let coordinates = SocketEndpointEvidence(attemptedRemote: Some(SocketEndpoint.Internet(peer)))
        let failure = NetworkIOException((NetworkPhase.HttpBody, NetworkErrorCode.SystemFailure), IOErrorKind.Other,
            0, Some(coordinates), nativeStatus: 5)
        let reset = NetworkIOException(NetworkPhase.TlsHandshake, NetworkErrorCode.ConnectionReset,
            IOErrorKind.BrokenPipe, 0, nativeStatus: 104)
        let (left, right) = MemoryDuplex.pair(readSteps: [TransferStep.Reset(reset)],
            writeSteps: [TransferStep.Failure(failure)])
        try {
            let refused = @AssertThrows[NetworkIOException](left.write(ByteView("bad")))
            @Expect(refEq(refused, failure) && refused.transferred == 0 && refused.nativeStatus == 5)
            @Expect(match ((refused.phase, refused.code)) { case (HttpBody, SystemFailure) => true; case _ => false })
            @Expect(match (refused.endpoints.getOrThrow().attemptedRemote) {
                case Some(Internet(address)) => address == peer
                case _ => false
            })
            @Expect(!left.isClosed() && left.write(ByteView("x")) == 1)
            let byte = [0u8]
            @Expect(right.read(byte) == 1 && byte[0] == b'x')
            let broken = @AssertThrows[NetworkIOException](left.read(byte))
            @Expect(refEq(broken, reset) && broken.nativeStatus == 104 && broken.transferred == 0)
            @Expect(match ((broken.phase, broken.code)) { case (TlsHandshake, ConnectionReset) => true; case _ => false })
            @Expect(left.isClosed() && byte[0] == b'x')
            @Expect(@AssertThrows[IOException](right.read(byte)).kind, IOErrorKind.BrokenPipe)
        } finally { left.abort(); right.abort() }
    }.await()
}
