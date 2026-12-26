package oros.net

@When[test]
import oros.concurrent.Channel
@When[test]
import oros.testing.ManualClock
@When[test]
import std.unittest.testmacro.*

/* Adapted from Wirestack src/internal/transport/{operation_context,
 * network_observation}_test.cj, d496a242fec98cc3271f8f71b5a79a3aba60feea
 * (Apache-2.0). Direct sink: no assumption that a protocol emits the event. */
@When[test]
private func attemptEvent(id: Int64): NetworkEvent {
    NetworkEvent(NetworkEventKind.AttemptCompleted, NetworkEventOutcome.Succeeded, attemptId: Some(id))
}

@When[test]
@Test
class NetworkEventTest {
    @TestCase
    func fifoDropsNewestAndReusesSlotsWithoutResettingDrops(): Unit {
        let _ = @AssertThrows[IllegalArgumentException](NetworkEventBuffer(capacity: 0))
        let _ = @AssertThrows[IllegalArgumentException](NetworkEventBuffer(capacity: 4097))
        @Expect(NetworkEventBuffer(capacity: 4096).snapshot().capacity, 4096)
        let single = NetworkEventBuffer(capacity: 1)
        @Expect(addNetworkEventCount(Int64.Max - 1, 2), Int64.Max)
        @Expect(addNetworkEventCount(Int64.Max, 1), Int64.Max)
        single.emit(attemptEvent(1)); single.emit(attemptEvent(2))
        @Expect(single.drain()[0].attemptId, Some(1))
        let fifo = NetworkEventBuffer(capacity: 2)
        for (id in 11..15) { fifo.emit(attemptEvent(id)) }
        let batch = fifo.drain()
        @Assert(batch.size, 2)
        @Expect(batch[0].attemptId, Some(11))
        @Expect(batch[1].attemptId, Some(12))
        fifo.emit(attemptEvent(19))
        @Expect(fifo.drain()[0].attemptId, Some(19))
        @Expect(fifo.snapshot().queuedEvents, 0)
        @Expect(fifo.snapshot().droppedEvents, 2)
    }

    @TestCase
    func positiveCorrelationAndTraceByteBounds(): Unit {
        let limit = "é" * 64
        let ctx = NetworkTraceContext(limit, spanId: limit)
        @Expect(ctx.traceId == limit && ctx.spanId == limit)
        let _ = @AssertThrows[IllegalArgumentException](NetworkTraceContext(""))
        let _ = @AssertThrows[IllegalArgumentException](NetworkTraceContext(limit + "x"))
        let _ = @AssertThrows[IllegalArgumentException](NetworkTraceContext("t", spanId: limit + "x"))
        let k = NetworkEventKind.StageCompleted
        let o = NetworkEventOutcome.Failed
        @Expect(NetworkEvent(k, o).occurredAt.isNone())
        let stamp = ManualClock().now()
        @Expect(NetworkEvent(k, o, occurredAt: Some(stamp)).occurredAt == Some(stamp))
        let event = NetworkEvent(k, o, trace: Some(ctx), connectionId: Some(1), requestId: Some(2),
            attemptId: Some(3), streamId: Some(4), connectionAttemptIndex: Some(5))
        @Expect(event.connectionId == Some(1) && event.requestId == Some(2) && event.attemptId == Some(3) &&
            event.streamId == Some(4) && event.connectionAttemptIndex == Some(5))
        for (bad in [-1, 0]) {
            let _ = @AssertThrows[IllegalArgumentException](NetworkEvent(k, o, connectionId: Some(bad)))
            let _ = @AssertThrows[IllegalArgumentException](NetworkEvent(k, o, requestId: Some(bad)))
            let _ = @AssertThrows[IllegalArgumentException](NetworkEvent(k, o, attemptId: Some(bad)))
            let _ = @AssertThrows[IllegalArgumentException](NetworkEvent(k, o, streamId: Some(bad)))
            let _ = @AssertThrows[IllegalArgumentException](NetworkEvent(k, o, connectionAttemptIndex: Some(bad)))
        }
    }

    @TestCase
    func concurrentBufferAccountsForEveryEventAcrossDrains(): Unit {
        let buffer = NetworkEventBuffer(capacity: 8)
        let start = Channel<Int64>(1)
        let emit = { base: Int64 => let _ = start.receive(); for (n in 1..=64) { buffer.emit(attemptEvent(base + n)) } }
        let first = spawn { emit(0) }
        let second = spawn { emit(64) }
        start.close()
        let taken = buffer.drain()
        let during = buffer.snapshot()
        @Expect(during.queuedEvents >= 0 && during.queuedEvents <= during.capacity)
        first.get(); second.get()
        let rest = buffer.drain()
        @Expect(taken.size + rest.size + buffer.snapshot().droppedEvents, 128)
    }
}
