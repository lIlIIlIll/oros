internal package oros.http.h2

@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
func gracefulDrainAfterPeerFailureKeepsTheOriginalTerminalOutcome(): Unit {
    let machine = Http2ConnectionStateMachine(Http2ConnectionRole.Server)
    let _ = machine.start()
    let _ = machine.acceptClientPreface(http2ClientPreface())
    let _ = machine.receive(encodeHttp2Settings([]))
    machine.markPeerStreamProcessed(Http2StreamId(1u32))
    @Assert(machine.finish(code: Http2ErrorCode.ProtocolError, reason: "peer ended before drain"))
    let original = machine.completion.getOrThrow()
    @Expect(machine.tryBeginDrain().isNone())
    @Expect(machine.completionCount, 1)
    @Expect(refEq(original, machine.completion.getOrThrow()))
}
