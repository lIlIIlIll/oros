/* Adapted from Wirestack src/internal/transport/scripted_transport_test.cj,
 * d496a242 (Apache-2.0). Use public Oros errors and scope tasks. */
package oros.testing

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import std.sync.Monitor
import std.unittest.*
import std.unittest.testmacro.*

private class DelayedDetach <: Clock & WakeToken {
    let time = ManualClock()
    let gate = Monitor()
    var detaching = false
    var ready = false
    var samplingFailure: ?Exception = None
    var beforeArm: () -> Unit = { => () }
    var afterDetach: () -> Unit = { => () }

    public func now(): MonotonicInstant {
        if (let Some(error) <- samplingFailure) { throw error }
        time.now()
    }
    public func scheduleWake(_: MonotonicInstant, _: () -> Unit): WakeToken { beforeArm(); this }
    public func cancelWake(): Unit {
        synchronized(gate) {
            detaching = true
            gate.notifyAll()
            while (!ready) { gate.wait() }
        }
        afterDetach()
    }
    func release(): Unit { synchronized(gate) { ready = true; gate.notifyAll() } }
}

@Test
class MemoryDuplexTest {
    @TestCase
    func abortWaitsForThePausedDelayToUnregister(): Unit {
        spawnScoped {
            let clock = DelayedDetach()
            let delay = TransferGate()
            let (left, right) = MemoryDuplex.pair(clock: clock, readSteps: [TransferStep.Delay(delay)])
            try {
                let options = IOOptions(deadline: Some(clock.now() + Duration.second))
                let reading = spawnScoped { left.read([0u8], options: options) }
                delay.awaitPending(1, clock)
                let closing = spawnScoped { left.abort() }
                try {
                    synchronized(clock.gate) { while (!clock.detaching) { clock.gate.wait() } }
                    @Expect(@AssertThrows[IOException](right.read([0u8])).kind, IOErrorKind.BrokenPipe)
                    @Expect(!left.isClosed() && closing.tryAwait().isNone())
                } finally { clock.release() }
                @Expect(@AssertThrows[IOException](reading.await()).kind, IOErrorKind.Closed)
                closing.await()
                @Expect(left.isClosed() && delay.pendingCount == 0)
            } finally { clock.release(); left.abort(); right.abort() }
        }.await()
    }

    @TestCase
    func abortSupersedesAnUncommittedCloseWithoutSendingEof(): Unit {
        spawnScoped {
            let clock = DelayedDetach()
            let (left, right) = MemoryDuplex.pair(clock: clock)
            clock.beforeArm = { => clock.cancelWake() }
            let options = IOOptions(deadline: Some(clock.now() + Duration.second))
            try {
                let closing = spawnScoped { left.close(options: options) }
                synchronized(clock.gate) { while (!clock.detaching) { clock.gate.wait() } }
                let aborting = spawnScoped { left.abort() }
                let follower = try {
                    @Expect(@AssertThrows[IOException](right.read([0u8])).kind, IOErrorKind.BrokenPipe)
                    let joining = spawnScoped { left.close() }
                    left.awaitCloseJoinForTest()
                    @Expect(!left.isClosed() && joining.tryAwait().isNone())
                    joining
                } finally { clock.release() }
                aborting.await()
                follower.await()
                @Expect(@AssertThrows[IOException](closing.await()).kind, IOErrorKind.Cancelled)
                @Expect(left.isClosed())
            } finally { clock.release(); left.abort(); right.abort() }
        }.await()
    }

    @TestCase
    func closeKeepsFirstDetachFailureAndReleasesBothDirections(): Unit {
        spawnScoped {
            let clock = DelayedDetach()
            clock.release()
            let (left, right) = MemoryDuplex.pair(clock: clock)
            let first = IllegalArgumentException("first")
            let second = IllegalStateException("second")
            let order = [0]
            clock.afterDetach = { =>
                order[0]++
                if (order[0] == 1) { throw first }
                throw second
            }
            try {
                let options = IOOptions(deadline: Some(clock.now() + Duration.second))
                let reported = @AssertThrows[IllegalArgumentException](left.close(options: options))
                @Expect(refEq(first, reported) && order[0] == 2 && left.isClosed())
                @Expect(@AssertThrows[IOException](right.write(ByteView("x"))).kind, IOErrorKind.BrokenPipe)
            } finally { left.abort(); right.abort() }
        }.await()
    }

    @TestCase
    func halfCloseKeepsTheWriteSlotThroughWakeRetirement(): Unit {
        spawnScoped {
            let clock = DelayedDetach()
            let (left, right) = MemoryDuplex.pair(clock: clock)
            try {
                let options = IOOptions(deadline: Some(clock.now() + Duration.second))
                let closing = spawnScoped { left.shutdownWrite(options: options) }
                try {
                    synchronized(clock.gate) { while (!clock.detaching) { clock.gate.wait() } }
                    @Expect(left.write(ByteView.empty), 0)
                    let busy = @AssertThrows[IOException](left.write(ByteView("x")))
                    @Expect(busy.kind == IOErrorKind.Busy && busy.transferred == 0)
                    @Expect(@AssertThrows[IOException](left.shutdownWrite()).kind, IOErrorKind.Busy)
                } finally { clock.release() }
                closing.await()
                @Expect(@AssertThrows[IOException](left.write(ByteView.empty)).kind, IOErrorKind.Closed)
                @Expect(right.read([0u8]), 0)
            } finally { clock.release(); left.abort(); right.abort() }
        }.await()
    }

    @TestCase
    func repeatedShutdownLeavesReadsOpenAndDoesNotReplaySteps(): Unit {
        spawnScoped {
            let (left, right) = MemoryDuplex.pair(writeSteps: [TransferStep.Failure(IOException(IOErrorKind.Other, 0))])
            try {
                let stop = CancellationSource()
                stop.cancel()
                @Expect(@AssertThrows[IOException](left.shutdownWrite(options: IOOptions(token: stop.token))).kind,
                    IOErrorKind.Cancelled)
                @Expect(@AssertThrows[IOException](left.write(ByteView("a"))).kind, IOErrorKind.Other)
                left.shutdownWrite()
                left.shutdownWrite()
                @Expect(@AssertThrows[IOException](left.write(ByteView.empty)).kind, IOErrorKind.Closed)
                @Expect(right.read([0u8]), 0)
                @Expect(right.write(ByteView("b")), 1)
                let byte = [0u8]
                @Expect(left.read(byte) == 1 && byte[0] == b'b' && !left.isClosed())
            } finally { left.close(); right.close() }
        }.await()
    }

    @TestCase
    func stoppedCloseAndClockFailureStillReleaseBothPipes(): Unit {
        spawnScoped {
            for (kind in [IOErrorKind.Cancelled, IOErrorKind.TimedOut, IOErrorKind.Faulted]) {
                let clock = DelayedDetach()
                clock.release()
                let (left, right) = MemoryDuplex.pair(clock: clock)
                try {
                    let foreignBudget = IOOptions(deadline: Some(ManualClock().now()))
                    let _ = @AssertThrows[IllegalArgumentException](left.close(options: foreignBudget))
                    @Expect(!left.isClosed())
                    let stop = CancellationSource()
                    if (kind == IOErrorKind.Cancelled) { stop.cancel() }
                    let options = IOOptions(token: stop.token, deadline: Some(clock.now()))
                    if (kind == IOErrorKind.Faulted) {
                        let failure = IllegalStateException("clock refused")
                        clock.samplingFailure = Some(failure)
                        let error = @AssertThrows[IllegalStateException](left.close(options: options))
                        @Expect(refEq(error, failure))
                    } else {
                        let error = @AssertThrows[IOException](left.close(options: options))
                        @Expect(error.kind == kind && error.transferred == 0)
                    }
                    @Expect(left.isClosed())
                    left.close()
                } finally { left.abort(); right.abort() }
            }
        }.await()
    }

    @TestCase
    func rejectsUnboundedOrInvalidScripts(): Unit {
        let _ = @AssertThrows[IllegalArgumentException](TransferGate(capacity: 0))
        let _ = @AssertThrows[IllegalArgumentException](MemoryDuplex.pair(readSteps: [TransferStep.Short(0)]))
        let _ = @AssertThrows[IllegalArgumentException](MemoryDuplex.pair(writeSteps: [TransferStep.Eof]))
        let steps = Array<TransferStep>(1025, repeat: TransferStep.Short(1))
        let _ = @AssertThrows[IllegalArgumentException](MemoryDuplex.pair(readSteps: steps))
        let _ = @AssertThrows[IllegalArgumentException](MemoryDuplex.pair(
            writeSteps: [TransferStep.Failure(IOException(IOErrorKind.Other, 1))]))
    }

    @TestCase
    func duplexShortStepsUseIndependentReadAndWriteCursors(): Unit {
        spawnScoped {
            let script = [TransferStep.Short(2), TransferStep.Short(1)]
            let (left, right) = MemoryDuplex.pair(readSteps: [TransferStep.Short(1)], writeSteps: script)
            script[0] = TransferStep.Short(3)
            try {
                @Expect(left.write(ByteView("abc")), 2)
                @Expect(left.write(ByteView("cd")), 1)
                let bytes = [0u8, 0u8, 0u8]
                @Expect(right.read(bytes), 3)
                @Expect(bytes, "abc".toArray())
                @Expect(right.write(ByteView("xyz")), 3)
                @Expect(left.read(bytes), 1)
                @Expect(bytes, "xbc".toArray())
                @Expect(left.read(bytes), 2)
                @Expect(bytes, "yzc".toArray())
                @Expect(left.write(ByteView("123")), 3)
            } finally { left.abort(); right.abort() }
        }.await()
    }

    @TestCase
    func emptyAndStoppedTransfersDoNotSpendSteps(): Unit {
        spawnScoped {
            let (left, right) = MemoryDuplex.pair(readSteps: [TransferStep.Eof], writeSteps: [TransferStep.Short(1)])
            try {
                let stop = CancellationSource()
                stop.cancel()
                let stopped = IOOptions(token: stop.token)
                @Expect(left.read([], options: stopped), 0)
                @Expect(left.write(ByteView.empty, options: stopped), 0)
                @Expect(@AssertThrows[IOException](left.write(ByteView("ab"), options: stopped)).kind,
                    IOErrorKind.Cancelled)
                @Expect(left.write(ByteView("ab")), 1)
                @Expect(right.write(ByteView("x")), 1)
                @Expect(left.read([0u8]), 0)
                @Expect(left.read([0u8]), 0)
            } finally { left.abort(); right.abort() }
        }.await()
    }

    @TestCase
    func failureKeepsIdentityAndResetAbortsThePeer(): Unit {
        spawnScoped {
            let failure = IOException(IOErrorKind.Other, 0, nativeStatus: 5)
            let reset = IOException(IOErrorKind.BrokenPipe, 0, nativeStatus: 104)
            let (left, right) = MemoryDuplex.pair(readSteps: [TransferStep.Reset(reset)],
                writeSteps: [TransferStep.Failure(failure)])
            try {
                @Expect(refEq(@AssertThrows[IOException](left.write(ByteView("a"))), failure))
                @Expect(!left.isClosed())
                @Expect(left.write(ByteView("b")), 1)
                let byte = [0u8]
                @Expect(right.read(byte), 1)
                @Expect(byte[0], b'b')
                @Expect(refEq(@AssertThrows[IOException](left.read(byte)), reset))
                @Expect(left.isClosed())
                @Expect(@AssertThrows[IOException](right.read(byte)).kind, IOErrorKind.BrokenPipe)
            } finally { left.abort(); right.abort() }
        }.await()
    }

    @TestCase
    func virtualWaiterReleasesBlockedOperationsInFifoOrder(): Unit {
        spawnScoped {
            let clock = SystemClock()
            let gate = TransferGate(capacity: 2)
            let steps = [TransferStep.Delay(gate)]
            let (a, firstPeer) = MemoryDuplex.pair(writeSteps: steps)
            let (b, secondPeer) = MemoryDuplex.pair(writeSteps: steps)
            try {
                let first = spawnScoped { a.write(ByteView("a")) }
                gate.awaitPending(1, clock)
                let second = spawnScoped { b.write(ByteView("b")) }
                gate.awaitPending(2, clock)
                @Expect(@AssertThrows[IOException](a.shutdownWrite()).kind, IOErrorKind.Busy)
                @Expect(@AssertThrows[IOException](a.write(ByteView("z"))).kind, IOErrorKind.Busy)
                @Expect(secondPeer.write(ByteView("y")), 1)
                let byte = [0u8]
                @Expect(b.read(byte), 1)
                @Expect(byte[0], b'y')
                @Assert(gate.releaseNext())
                @Expect(first.await(), 1)
                @Expect(second.tryAwait().isNone())
                @Assert(gate.releaseNext())
                @Expect(second.await(), 1)
                @Expect(!gate.releaseNext())
                @Expect(firstPeer.read(byte), 1)
                @Expect(byte[0], b'a')
                a.shutdownWrite()
                @Expect(firstPeer.read(byte), 0)
            } finally { a.abort(); b.abort(); firstPeer.abort(); secondPeer.abort() }
        }.await()
    }

    @TestCase
    func operationClaimsAllowDuplexButRejectSameDirectionConcurrency(): Unit {
        spawnScoped {
            let gate = TransferGate(capacity: 2)
            let steps = [TransferStep.Delay(gate)]
            let (left, right) = MemoryDuplex.pair(readSteps: steps, writeSteps: steps)
            try {
                let byte = [0u8]
                let read = spawnScoped { left.read(byte) }
                gate.awaitPending(1, left.clock)
                let write = spawnScoped { left.write(ByteView("w")) }
                gate.awaitPending(2, left.clock)
                @Expect(@AssertThrows[IOException](left.read([0u8])).kind, IOErrorKind.Busy)
                @Expect(@AssertThrows[IOException](left.write(ByteView("z"))).kind, IOErrorKind.Busy)
                @Expect(right.write(ByteView("r")), 1)
                @Assert(gate.releaseNext() && gate.releaseNext())
                @Expect(read.await() == 1 && byte[0] == b'r')
                @Expect(write.await() == 1 && right.read(byte) == 1 && byte[0] == b'w')
                @Expect(right.write(ByteView("x")) == 1 && left.read(byte) == 1 && byte[0] == b'x')
                @Expect(left.write(ByteView("y")) == 1 && right.read(byte) == 1 && byte[0] == b'y')
            } finally { left.abort(); right.abort() }
        }.await()
    }

    @TestCase
    func cancellationWinsAReleaseRaceAndCleansWaiter(): Unit {
        spawnScoped {
            for (cancel in [true, false]) {
                let gate = TransferGate(capacity: 1)
                let (left, right) = MemoryDuplex.pair(readSteps: [TransferStep.Delay(gate)],
                    writeSteps: [TransferStep.Delay(gate)])
                try {
                    let source = CancellationSource()
                    let buffer = [91u8]
                    let blocked = spawnScoped { left.read(buffer, options: IOOptions(token: source.token)) }
                    gate.awaitPending(1, left.clock)
                    @Expect(@AssertThrows[IOException](left.write(ByteView("x"))).kind, IOErrorKind.Busy)
                    if (cancel) { source.cancel() } else { left.abort() }
                    let _ = gate.releaseNext()
                    let failure = @AssertThrows[IOException](blocked.await())
                    @Expect(failure.kind, if (cancel) { IOErrorKind.Cancelled } else { IOErrorKind.Closed })
                    @Expect(failure.transferred == 0 && buffer[0] == 91u8 && gate.pendingCount == 0)
                } finally { left.abort(); right.abort() }
            }
        }.await()
    }
}
