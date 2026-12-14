package oros.http

@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.http.h2.{Http2ConnectionRole, Http2ConnectionStateMachine, Http2FrameParser,
    decodeHttp2Ping, encodeHttp2Ping, encodeHttp2Settings}
@When[test]
import oros.io.DirectMemoryStream
@When[test]
import oros.testing.ManualClock
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
@Test
class Http2HealthTest {
    @TestCase
    func pingCodecAndConnectionAckPreserveOpaqueBytes(): Unit {
        let payload: Array<Byte> = [0, 1, 2, 3, 4, 5, 6, 255]
        let machine = Http2ConnectionStateMachine(Http2ConnectionRole.Client)
        let _ = machine.start()
        let _ = machine.receive(encodeHttp2Settings([]))
        let reply = machine.receive(encodeHttp2Ping(payload)).outbound
        @Expect(reply.size, 1)
        let acknowledgement = decodeHttp2Ping(reply[0])
        @Expect(acknowledgement.ack)
        @Expect(acknowledgement.opaqueData, payload)
        @Expect(machine.receive(reply[0]).outbound.isEmpty())
    }

    @TestCase
    func idleProbeIsSingleOutstandingAndMatchingAckRestoresHealth(): Unit {
        let wire = DirectMemoryStream()
        let clock = ManualClock()
        let writer = Http2WriteScheduler(wire, clock: clock)
        let health = Http2HealthWatch(clock, Http2HealthPolicy(idleTimeout: 10 * Duration.millisecond,
            pingTimeout: 5 * Duration.millisecond))
        let pump = spawnScoped { writer.run() }
        try {
            @Expect(health.poll(writer).probe.isNone())
            clock.advance(10 * Duration.millisecond)
            let first = health.poll(writer)
            @Expect(first.state, Http2HealthState.ProbePending)
            @Expect(written(first.probe.getOrThrow().wait()))
            @Expect(health.poll(writer).probe.isNone())
            let emitted = Http2FrameParser().feed(wire.toArray())
            @Expect(emitted.size, 1)
            let actual = decodeHttp2Ping(emitted[0]).opaqueData
            let _ = health.inbound(encodeHttp2Ping(Array<Byte>(8, repeat: 255u8), ack: true))
            @Expect(health.poll(writer).state, Http2HealthState.ProbePending)
            let _ = health.inbound(encodeHttp2Ping(actual, ack: true))
            @Expect(health.poll(writer).state, Http2HealthState.Healthy)
            clock.advance(10 * Duration.millisecond)
            let second = health.poll(writer).probe.getOrThrow()
            @Expect(written(second.wait()))
            let both = Http2FrameParser().feed(wire.toArray())
            @Expect(both.size, 2)
            let latest = decodeHttp2Ping(both[1]).opaqueData
            @Expect(actual != latest)
            let _ = health.inbound(encodeHttp2Ping(actual, ack: true))
            @Expect(health.poll(writer).state, Http2HealthState.ProbePending)
            clock.advance(5 * Duration.millisecond)
            @Expect(health.inbound(encodeHttp2Ping(latest, ack: true)))
            let failed = health.poll(writer)
            @Expect(failed.state, Http2HealthState.Unhealthy)
            @Expect(failed.probe.isNone() && failed.nextCheck.isNone())
            @Expect(Http2FrameParser().feed(wire.toArray()).size, 2)
        } finally { writer.close(); let _ = pump.await() }
    }

    @TestCase
    func ordinaryActivityDefersIdleProbeAndADeadlineWithoutAnyAckExpires(): Unit {
        let clock = ManualClock()
        let writer = Http2WriteScheduler(DirectMemoryStream(), clock: clock)
        let health = Http2HealthWatch(clock, Http2HealthPolicy(idleTimeout: 10 * Duration.millisecond,
            pingTimeout: 5 * Duration.millisecond))
        try {
            clock.advance(9 * Duration.millisecond)
            let _ = health.inbound(encodeHttp2Settings([]))
            clock.advance(9 * Duration.millisecond)
            @Expect(health.poll(writer).probe.isNone())
            @Expect(writer.pendingWrites, 0)
            health.outbound()
            clock.advance(9 * Duration.millisecond)
            @Expect(health.poll(writer).probe.isNone())
            clock.advance(Duration.millisecond)
            @Expect(health.poll(writer).probe.isSome())
            let _ = health.inbound(encodeHttp2Settings([]))
            clock.advance(5 * Duration.millisecond)
            @Expect(health.poll(writer).state, Http2HealthState.Unhealthy)
            @Expect(writer.pendingWrites, 1)
        } finally { health.close(); writer.abort() }
    }
}

@When[test]
private func written(state: Http2WriteState): Bool {
    match (state) { case Http2WriteState.Written => true; case _ => false }
}
