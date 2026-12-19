/* Adapted from Wirestack src/internal/transport/memory_transport_listener_test.cj,
 * d496a242 (Apache-2.0). Delayed publication controls the FIFO, not task scheduling. */
package oros.testing

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, MonotonicInstant, WakeToken}
import std.sync.Monitor
import std.unittest.*
import std.unittest.testmacro.*

private class ListenerClock <: Clock {
    let time = ManualClock()
    private let gate = Monitor()
    private var armed = false
    var failDetach = false
    public func now(): MonotonicInstant { time.now() }
    public func scheduleWake(at: MonotonicInstant, action: () -> Unit): WakeToken {
        let alarm = time.scheduleWake(at, action)
        synchronized(gate) { armed = true; gate.notifyAll() }
        if (failDetach) { return FailingListenerAlarm(alarm) }
        alarm
    }
    func awaitRegistration(): Unit { synchronized(gate) { while (!armed) { gate.wait() } } }
}

private class FailingListenerAlarm <: WakeToken {
    private let alarm: WakeToken
    init(alarm: WakeToken) { this.alarm = alarm }
    public func cancelWake(): Unit { alarm.cancelWake(); throw IllegalStateException("detach failed") }
}

private func acceptByte(listener: MemoryListener, expected: Byte): Unit {
    let server = listener.accept()
    try {
        let buffer = [0u8]
        @Expect(server.read(buffer), 1)
        @Expect(buffer[0], expected)
    } finally { server.close() }
}

@Test
class MemoryListenerTest {
    @TestCase
    func rejectsInvalidListenerAndSchedulerBounds(): Unit {
        let _ = @AssertThrows[IllegalArgumentException](MemoryListener(backlog: 0))
        let _ = @AssertThrows[IllegalArgumentException](MemoryListener(capacity: 0))
        let _ = @AssertThrows[IllegalArgumentException](MemoryListener(maxChunk: 0))
        let _ = @AssertThrows[IllegalArgumentException](MemoryListener(maxDeferred: 0))
    }

    @TestCase
    func listenerDeliversConnectionsInFifoOrderAndBoundsBacklog(): Unit {
        spawnScoped {
            let listener = MemoryListener(backlog: 2, capacity: 8, maxChunk: 1)
            let first = listener.connect()
            let second = listener.connect()
            try {
                @Expect(listener.queuedCount, 2)
                @Expect(@AssertThrows[IOException](listener.connect()).kind, IOErrorKind.Busy)
                @Expect(first.write(ByteView("ab")), 1)
                @Expect(second.write(ByteView("b")), 1)
                acceptByte(listener, b'a')
                let third = listener.connect()
                try {
                    @Expect(third.write(ByteView("c")), 1)
                    acceptByte(listener, b'b')
                    acceptByte(listener, b'c')
                } finally { third.close() }
            } finally { first.close(); second.close(); listener.close() }
        }.await()
    }

    @TestCase
    func schedulerDefersDeliveryAndReleasesFailedReservations(): Unit {
        spawnScoped {
            let listener = MemoryListener(backlog: 2, maxDeferred: 1)
            let first = listener.connect(deferred: true)
            try {
                @Expect(@AssertThrows[IOException](listener.connect(deferred: true)).kind, IOErrorKind.Busy)
                @Expect(listener.pendingCount == 1 && listener.queuedCount == 1)
                let second = listener.connect()
                try {
                    let expired = IOOptions(deadline: Some(listener.clock.now()))
                    @Expect(@AssertThrows[IOException](listener.accept(options: expired)).kind, IOErrorKind.TimedOut)
                    @Expect(first.write(ByteView("a")), 1)
                    @Expect(second.write(ByteView("b")), 1)
                    @Expect(listener.publishNext() && !listener.publishNext())
                    @Expect(listener.pendingCount, 0)
                    acceptByte(listener, b'a')
                    acceptByte(listener, b'b')
                } finally { second.close() }
            } finally { listener.close(); first.close() }
        }.await()
    }

    @TestCase
    func schedulerRunsMultipleConnectionsInStableFifoOrder(): Unit {
        spawnScoped {
            let listener = MemoryListener(backlog: 3, maxDeferred: 3)
            let first = listener.connect(deferred: true)
            let second = listener.connect(deferred: true)
            try {
                @Expect(first.write(ByteView("a")), 1)
                @Expect(second.write(ByteView("b")), 1)
                @Expect(listener.publishNext() && listener.publishNext() && !listener.publishNext())
                @Expect(listener.pendingCount, 0)
                acceptByte(listener, b'a')
                acceptByte(listener, b'b')
            } finally { listener.close(); first.close(); second.close() }
        }.await()
    }

    @TestCase
    func cancellationAndDeadlineWakeAcceptWithoutClosingListener(): Unit {
        spawnScoped {
            for (cancel in [false, true]) {
                let clock = ListenerClock()
                let listener = MemoryListener(clock: clock)
                let stop = CancellationSource()
                let budget = IOOptions(token: stop.token, deadline: Some(clock.now() + Duration.second))
                try {
                    let pending = spawnScoped { listener.accept(options: budget) }
                    clock.awaitRegistration()
                    @Expect(@AssertThrows[IOException](listener.accept()).kind, IOErrorKind.Busy)
                    if (cancel) { stop.cancel() } else { clock.time.advance(Duration.second) }
                    let failure = @AssertThrows[IOException](pending.await())
                    @Expect(failure.kind, if (cancel) { IOErrorKind.Cancelled } else { IOErrorKind.TimedOut })
                    @Expect(failure.transferred == 0 && !listener.isClosed() && clock.time.pending == 0)
                    let client = listener.connect()
                    try { @Expect(client.write(ByteView("a")), 1); acceptByte(listener, b'a') }
                    finally { client.close() }
                } finally { listener.close() }
            }
        }.await()
    }

    @TestCase
    func closeWakesAcceptAndAbortsOwnedConnectionsIdempotently(): Unit {
        spawnScoped {
            let clock = ListenerClock()
            let listener = MemoryListener(clock: clock)
            let held = listener.connect()
            let accepted = listener.accept()
            let first = listener.connect(deferred: true)
            let second = listener.connect()
            try {
                let options = IOOptions(deadline: Some(clock.now() + Duration.second))
                let blocked = spawnScoped { listener.accept(options: options) }
                clock.awaitRegistration()
                listener.close()
                listener.close()
                @Expect(@AssertThrows[IOException](blocked.await()).kind, IOErrorKind.Closed)
                @Expect(listener.queuedCount == 0 && listener.pendingCount == 0 && !listener.publishNext())
                for (client in [first, second]) {
                    @Expect(@AssertThrows[IOException](client.read([0u8])).kind, IOErrorKind.BrokenPipe)
                }
                @Expect(held.write(ByteView("a")), 1)
                let byte = [0u8]
                @Expect(accepted.read(byte) == 1 && byte[0] == b'a')
            } finally { first.abort(); second.abort(); held.abort(); accepted.abort(); listener.close() }
        }.await()
    }

    @TestCase
    func detachFailureKeepsTheOnlyQueuedConnection(): Unit {
        spawnScoped {
            let clock = ListenerClock()
            let listener = MemoryListener(clock: clock)
            let client = listener.connect()
            try {
                clock.failDetach = true
                let options = IOOptions(deadline: Some(clock.now() + Duration.second))
                let _ = @AssertThrows[IllegalStateException](listener.accept(options: options))
                @Expect(listener.queuedCount == 1 && clock.time.pending == 0)
                @Expect(client.write(ByteView("a")), 1)
                acceptByte(listener, b'a')
            } finally { client.abort(); listener.close() }
        }.await()
    }
}
