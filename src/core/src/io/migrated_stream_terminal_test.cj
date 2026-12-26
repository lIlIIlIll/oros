/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0),
 * src/internal/transport/lifecycle_test.cj and src/net/package_test.cj.
 * Exercise the actual host terminal cell, not a second lifecycle model. */
package oros.io

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
import std.sync.SyncCounter
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import std.unittest.*
import std.unittest.testmacro.*

private func requireRejectedLanes(stream: StreamViews): Unit {
    let byte = [73u8]
    let read = @AssertThrows[IOException](stream.async.reader.getOrThrow().read(byte, options: IOOptions()).await())
    let write = @AssertThrows[IOException](stream.direct.writer.getOrThrow().write(ByteView("x"), options: IOOptions()))
    @Expect(read.kind == IOErrorKind.Closed && read.transferred == 0)
    @Expect(write.kind == IOErrorKind.Closed && write.transferred == 0)
    @Expect(byte, [73u8])
}

@Test
func closingAndRetiredStreamRejectBothLanesWithoutProviderCalls(): Unit {
    for (aborting in [false, true]) {
        let window = TerminalDetachTestWindow()
        let binding = TerminalSequenceTestBinding(beforeShutdown: window.hold)
        let engine = ProviderEngine(EngineLimits(4096, 2, 1), SystemClock())
        try {
            let stream = engine.bindStream(binding, terminalSequenceCapabilities())
            spawnScoped {
                let end = if (aborting) { stream.async.abort() } else { stream.async.close() }
                try {
                    @Assert(window.waitForDetachWithin(5 * Duration.second))
                    @Expect(!end.isCompleted && !stream.direct.isClosed())
                    requireRejectedLanes(stream)
                    let join = stream.async.close()
                    @Expect(!join.isCompleted)
                    window.release()
                    join.await()
                } finally { window.release() }
                end.await()
                @Expect(stream.direct.isClosed() && stream.async.isClosed())
                requireRejectedLanes(stream)
                stream.direct.close()
                stream.direct.abort()
                @Expect(binding.dataInvokeCount, 0)
                @Expect(binding.closeCount, 1)
                @Expect(binding.shutdownCount, 1)
                @Expect(binding.closeForbidsDrain, aborting)
            }.await()
        } finally { window.release(); engine.shutdown() }
    }
}

@Test
func completedCloseFailureSurvivesNewCloseAndAbortCalls(): Unit {
    let result = Completion.forIOFailure(IOErrorKind.Faulted.statusCode, 0, nativeStatus: 5)
    let binding = TerminalSequenceTestBinding(closeResult: result)
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), SystemClock())
    try {
        let stream = engine.bindStream(binding, terminalSequenceCapabilities())
        spawnScoped {
            let original = stream.async.close()
            let failure = @AssertThrows[IOException](original.await())
            @Expect(failure.kind == IOErrorKind.Faulted && failure.nativeStatus == 5 && failure.transferred == 0)
            @Expect(stream.direct.isClosed())
            requireRejectedLanes(stream)
            stream.direct.abort()
            stream.direct.close()
            @Expect(refEq(failure, @AssertThrows[IOException](original.await())))
            @Expect(binding.closeCount == 1 && binding.shutdownCount == 1 && binding.dataInvokeCount == 0)
        }.await()
    } finally { engine.shutdown() }
}

@Test
func stoppedCloseDisablesDrainButStillRetiresTheOnlySlot(): Unit {
    let clock = SystemClock()
    let stop = CancellationSource()
    stop.cancel()
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), clock)
    try {
        spawnScoped {
            for ((options, kind) in [(IOOptions(token: stop.token), IOErrorKind.Cancelled),
                (IOOptions(deadline: Some(clock.now())), IOErrorKind.TimedOut)]) {
                let binding = TerminalSequenceTestBinding()
                let stream = engine.bindStream(binding, terminalSequenceCapabilities())
                let failure = @AssertThrows[IOException](stream.direct.close(options: options))
                @Expect(failure.kind == kind && failure.transferred == 0)
                @Expect(stream.async.isClosed() && binding.closeForbidsDrain)
                stream.async.close(options: options).await()
                stream.direct.abort()
                @Expect(binding.closeCount == 1 && binding.shutdownCount == 1)
            }
        }.await()
    } finally { engine.shutdown() }
}

private class TerminalSampleClock <: Clock {
    let initial = SystemClock().now()
    let failure = IllegalStateException("Unexpected terminal clock read")
    var refuse = false
    public func now(): MonotonicInstant {
        if (refuse) { throw failure }
        initial
    }
    public func scheduleWake(_: MonotonicInstant, _: () -> Unit): WakeToken {
        throw IllegalStateException("Unexpected terminal timer")
    }
}

@Test
func settledStreamsIgnoreStopsAndClockReadsAfterEveryTerminalOutcome(): Unit {
    let clock = TerminalSampleClock()
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), clock)
    let stopped = CancellationSource()
    stopped.cancel()
    try {
        spawnScoped {
            for ((abort, fails) in [(false, false), (true, false), (false, true)]) {
                clock.refuse = false
                let result = if (fails) { Completion.forIOFailure(IOErrorKind.Faulted.statusCode, 0, nativeStatus: 5) }
                    else { Completion(0) }
                let binding = TerminalSequenceTestBinding(closeResult: result)
                let stream = engine.bindStream(binding, terminalSequenceCapabilities())
                let end = if (abort) { stream.async.abort() } else { stream.async.close() }
                if (fails) {
                    @Expect(@AssertThrows[IOException](end.await()).nativeStatus, 5)
                } else { end.await() }
                clock.refuse = true
                stream.direct.close(options: IOOptions(token: stopped.token))
                stream.async.close(options: IOOptions(deadline: Some(clock.initial + Duration.second))).await()
                stream.direct.abort()
                @Expect(stream.direct.isClosed() && binding.closeCount == 1 && binding.shutdownCount == 1)
                @Expect(binding.closeForbidsDrain, abort)
                if (fails) { @Expect(@AssertThrows[IOException](end.await()).nativeStatus, 5) }
            }
        }.await()
    } finally { clock.refuse = false; engine.shutdown() }
}

@Test
func deadlineOnJoinCannotReleaseAnUnretiredStream(): Unit {
    let clock = SystemClock()
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), clock)
    let window = TerminalDetachTestWindow()
    let binding = TerminalSequenceTestBinding(beforeShutdown: window.hold)
    try {
        let stream = engine.bindStream(binding, terminalSequenceCapabilities())
        spawnScoped {
            let first = stream.async.close()
            let joined = try {
                @Assert(window.waitForDetachWithin(5 * Duration.second))
                let again = stream.async.close(options: IOOptions(deadline: Some(clock.now())))
                @Expect(refEq(again, first))
                @Expect(!again.isCompleted && !stream.direct.isClosed())
                @Expect(binding.closeCount == 1 && binding.shutdownCount == 0)
                again
            } finally { window.release() }
            first.await()
            joined.await()
            @Expect(stream.direct.isClosed() && binding.shutdownCount == 1 && !binding.closeForbidsDrain)
        }.await()
    } finally { window.release(); engine.shutdown() }
}

@Test
func failedStreamDeadlineSampleDisablesDrainAndRetiresBeforeRethrow(): Unit {
    let clock = TerminalSampleClock()
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), clock)
    let binding = TerminalSequenceTestBinding()
    try {
        let stream = engine.bindStream(binding, terminalSequenceCapabilities())
        spawnScoped {
            clock.refuse = true
            let operation = stream.async.close(options: IOOptions(deadline: Some(clock.initial + Duration.second)))
            let failure = @AssertThrows[IllegalStateException](operation.await())
            @Expect(refEq(failure, clock.failure) && stream.direct.isClosed())
            @Expect(binding.closeCount == 1 && binding.shutdownCount == 1 && binding.closeForbidsDrain)
            stream.direct.close()
            @Expect(refEq(failure, @AssertThrows[IllegalStateException](operation.await())))
        }.await()
    } finally { clock.refuse = false; engine.shutdown() }
}

@Test
func competingTerminalsJoinOneRealAdapterRetirement(): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), SystemClock())
    try {
        spawnScoped {
            for (_ in 0..100) {
                let window = TerminalDetachTestWindow()
                let binding = TerminalSequenceTestBinding(beforeShutdown: window.hold)
                let stream = engine.bindStream(binding, terminalSequenceCapabilities())
                let first = stream.async.close()
                let joins = try {
                    @Assert(window.waitForDetachWithin(5 * Duration.second))
                    let arrived = SyncCounter(24)
                    let calls = Array<ScopeTask<Unit>>(24, { i => spawnScoped {
                        let op = if (i % 2 == 0) { stream.async.close() } else { stream.async.abort() }
                        arrived.dec()
                        op.await()
                    } })
                    arrived.waitUntilZero(timeout: 5 * Duration.second)
                    for (call in calls) { @Expect(call.tryAwait().isNone()) }
                    calls
                } finally { window.release() }
                first.await()
                for (op in joins) { op.await() }
                @Expect(stream.direct.isClosed() && binding.closeCount == 1 && binding.shutdownCount == 1)
            }
        }.await()
    } finally { engine.shutdown() }
}
