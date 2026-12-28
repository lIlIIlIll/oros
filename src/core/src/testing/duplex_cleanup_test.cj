package oros.testing

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.io.{IOErrorKind, IOException}
import std.sync.Monitor
import std.unittest.*
import std.unittest.testmacro.*

private class RegistrationWindow {
    private let gate = Monitor()
    private var reached = false
    private var released = false

    func pause(): Unit {
        synchronized(gate) {
            reached = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
    }

    func awaitEntry(): Unit { synchronized(gate) { while (!reached) { gate.wait() } } }
    func resume(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

@Test
class DuplexCleanupTest {
    @TestCase
    func abortBeforeRegistrationCannotStrandALateDelay(): Unit {
        spawnScoped {
            let window = RegistrationWindow()
            let barrier = TransferGate()
            let (left, right) = MemoryDuplex.pair(readSteps: [TransferStep.Delay(barrier)])
            left.beforeDelayRegistration = Some({ _ => window.pause() })
            let byte = [77u8]
            try {
                let read = spawnScoped { left.read(byte) }
                window.awaitEntry()
                let abort = spawnScoped { left.abort() }
                // The peer's broken pipe proves the wake list was already detached.
                let error = @AssertThrows[IOException](right.read([0u8]))
                @Expect(error.kind == IOErrorKind.BrokenPipe && abort.tryAwait().isNone())
                window.resume()
                let stopped = @AssertThrows[IOException](read.await())
                @Expect(stopped.kind == IOErrorKind.Closed && stopped.transferred == 0 && byte[0] == 77u8)
                abort.await()
                @Expect(left.isClosed() && !barrier.releaseNext())
            } finally { window.resume(); left.abort(); right.abort() }
        }.await()
    }

    @TestCase
    func bothDelayedDirectionsRetireAfterRepeatedSlotReuse(): Unit {
        spawnScoped {
            let reads = TransferGate(capacity: 1)
            let writes = TransferGate(capacity: 1)
            let script = Array<TransferStep>(4, repeat: TransferStep.Delay(reads))
            let (left, right) = MemoryDuplex.pair(readSteps: script, writeSteps: [TransferStep.Delay(writes)])
            try {
                let sending = spawnScoped { left.write(ByteView("x")) }
                writes.awaitPending(1, left.clock)
                for (index in 0..3) {
                    let byte = [0u8]
                    let reading = spawnScoped { left.read(byte) }
                    reads.awaitPending(1, left.clock)
                    @Assert(right.write(ByteView([UInt8(index + 1)])), 1)
                    @Assert(reads.releaseNext())
                    @Expect(reading.await() == 1 && byte[0] == UInt8(index + 1))
                }
                let last = spawnScoped { left.read([0u8]) }
                reads.awaitPending(1, left.clock)
                left.close()
                @Expect(@AssertThrows[IOException](last.await()).kind, IOErrorKind.Closed)
                @Expect(@AssertThrows[IOException](sending.await()).kind, IOErrorKind.Closed)
                @Expect(left.isClosed() && reads.pendingCount == 0 && writes.pendingCount == 0)
                @Expect(right.read([0u8]), 0)
            } finally { left.abort(); right.abort() }
        }.await()
    }

    @TestCase
    func resetWakesTheOppositeDelayAndKeepsTheInjectedCause(): Unit {
        spawnScoped {
            let barrier = TransferGate()
            let reset = IOException(IOErrorKind.Faulted, 0, nativeStatus: 104)
            let (left, right) = MemoryDuplex.pair(readSteps: [TransferStep.Delay(barrier)],
                writeSteps: [TransferStep.Reset(reset)])
            try {
                let reading = spawnScoped { left.read([0u8]) }
                barrier.awaitPending(1, left.clock)
                let failure = @AssertThrows[IOException](left.write(ByteView("x")))
                @Expect(refEq(failure, reset) && left.isClosed() && barrier.pendingCount == 0)
                @Expect(@AssertThrows[IOException](reading.await()).kind, IOErrorKind.Closed)
                @Expect(@AssertThrows[IOException](right.read([0u8])).kind, IOErrorKind.BrokenPipe)
            } finally { left.abort(); right.abort() }
        }.await()
    }

    // Wirestack d496a242 src/internal/transport/lifecycle_test.cj (Apache-2.0).
    // A real delayed read occupies one of the two slots. Closing must detach
    // the other slot before callback re-entry, including on scripted reset.
    @TestCase
    func everyTerminalPathDetachesRegistrationsBeforeReentry(): Unit {
        spawnScoped {
            for (mode in ["close", "abort", "reset"]) {
                let barrier = TransferGate()
                let reset = IOException(IOErrorKind.Faulted, 0, nativeStatus: 104)
                let (left, right) = MemoryDuplex.pair(readSteps: [TransferStep.Delay(barrier)],
                    writeSteps: [TransferStep.Reset(reset)])
                let calls = [0, 0, 0, 0, 0]
                left.beforeDelayRegistration = Some({ registry =>
                    let removed = registry.registerCleanup { => calls[0]++ }
                    removed.unregister()
                    let _ = registry.registerCleanup { =>
                        calls[1]++
                        if (registry.activeCleanupCount != 0 || registry.tryComplete()) {
                            throw IllegalStateException("Reentrant cleanup reclaimed the terminal")
                        }
                        try { left.abort() } catch (_: IllegalStateException) { calls[3]++ }
                        let late = registry.registerCleanup { => calls[2]++ }
                        late.unregister()
                    }
                    let spare = registry.registerCleanup { => calls[0]++ }
                    try { let _ = registry.registerCleanup { => calls[0]++ } }
                    catch (_: IllegalStateException) { calls[4]++ }
                    finally { spare.unregister() }
                })
                try {
                    let reading = spawnScoped { left.read([0u8]) }
                    barrier.awaitPending(1, left.clock)
                    if (mode == "close") {
                        left.close()
                    } else if (mode == "abort") {
                        left.abort()
                    } else {
                        @Expect(refEq(@AssertThrows[IOException](left.write(ByteView("x"))), reset))
                    }
                    @Expect(@AssertThrows[IOException](reading.await()).kind, IOErrorKind.Closed)
                    left.close()
                    left.abort()
                    @Expect(left.isClosed() && calls == [0, 1, 1, 1, 1] && barrier.pendingCount == 0)
                } finally { left.abort(); right.abort() }
            }
        }.await()
    }

    @TestCase
    func failedWakeStillRetiresBothPipesAndReachesJoinedClosers(): Unit {
        spawnScoped {
            let window = RegistrationWindow()
            let barrier = TransferGate()
            let (left, right) = MemoryDuplex.pair(readSteps: [TransferStep.Delay(barrier)])
            let fault = IllegalStateException("wake failed")
            left.beforeDelayRegistration = Some({ registry =>
                let _ = registry.registerCleanup { => window.pause(); throw fault }
            })
            try {
                let reading = spawnScoped { left.read([0u8]) }
                barrier.awaitPending(1, left.clock)
                let leader = spawnScoped { left.close() }
                window.awaitEntry()
                let follower = spawnScoped { left.close() }
                left.awaitCloseJoinForTest()
                let byte = [77u8]
                let refused = @AssertThrows[IOException](left.read(byte))
                let blocked = @AssertThrows[IOException](left.write(ByteView("x")))
                @Expect(refused.kind == IOErrorKind.Closed && refused.transferred == 0 && byte[0] == 77u8)
                @Expect(blocked.kind == IOErrorKind.Closed && blocked.transferred == 0 && !left.isClosed())
                window.resume()
                @Expect(refEq(@AssertThrows[IllegalStateException](leader.await()), fault))
                @Expect(refEq(@AssertThrows[IllegalStateException](follower.await()), fault))
                @Expect(@AssertThrows[IOException](reading.await()).kind, IOErrorKind.Closed)
                @Expect(left.isClosed() && barrier.pendingCount == 0 && right.read(byte) == 0)
                @Expect(@AssertThrows[IOException](right.write(ByteView("x"))).kind, IOErrorKind.BrokenPipe)
            } finally { window.resume(); left.abort(); right.abort() }
        }.await()
    }

    @TestCase
    func eachFinOrderKeepsTheOtherLaneUntilItsOwnEnd(): Unit {
        spawnScoped {
            for (readFirst in [false, true]) {
                let (left, right) = MemoryDuplex.pair()
                let (first, second) = if (readFirst) { (right, left) } else { (left, right) }
                try {
                    first.shutdownWrite()
                    first.shutdownWrite()
                    let byte = [77u8]
                    @Expect(second.read(byte) == 0 && byte[0] == 77u8)
                    let refused = @AssertThrows[IOException](first.write(ByteView("x")))
                    @Expect(refused.kind == IOErrorKind.Closed && refused.transferred == 0)
                    @Expect(second.write(ByteView("b")) == 1 && first.read(byte) == 1 && byte[0] == b'b')
                    second.shutdownWrite()
                    second.shutdownWrite()
                    @Expect(first.read(byte) == 0 && !first.isClosed() && !second.isClosed())
                    left.close()
                    left.close()
                    left.abort()
                    @Expect(left.isClosed() && @AssertThrows[IOException](left.read(byte)).kind == IOErrorKind.Closed)
                    @Expect(@AssertThrows[IOException](left.write(ByteView("x"))).kind, IOErrorKind.Closed)
                    @Expect(right.read(byte), 0)
                } finally { left.abort(); right.abort() }
            }
        }.await()
    }

    @TestCase
    func cleanupErrorTakesPriorityWithoutSkippingTheWinner(): Unit {
        let fault = try {
            let _ = blackBox(Array<Byte>(Int64.Max, repeat: 0))
            throw IllegalStateException("Expected allocation refusal")
        } catch (error: OutOfMemoryError) { error }
        let completion = OperationCompletion()
        let seen = [0]
        let _ = completion.registerCleanup { => throw IllegalArgumentException("first exception") }
        let _ = completion.registerCleanup { => throw fault }
        let _ = completion.registerCleanup { => seen[0] = 1 }
        let thrown = try {
            let _ = completion.tryComplete { => seen[0] *= 2 }
            throw IllegalStateException("Expected the original allocation error")
        } catch (error: OutOfMemoryError) { error }
        @Expect(refEq(thrown, fault) && seen[0] == 2 && !completion.tryComplete())
    }
}
