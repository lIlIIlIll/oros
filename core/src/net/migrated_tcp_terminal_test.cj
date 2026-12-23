/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/net/package_test.cj (Apache-2.0). Stop and release are different
 * observations: only the binding's actual retirement publishes a terminal. */
package oros.net

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, EngineLimits, IOErrorKind, IOException,
    IOOptions, Operation, OperationRequest, ProviderBinding, ProviderEngine, ProviderHost, RegistrationToken, StopContext,
    TerminationMode}
import oros.testing.{ManualClock, RetirementStage, ScriptedRetirementBinding}
import oros.time.{Clock, MonotonicInstant, WakeToken}
import std.net.IPSocketAddress
import std.sync.{AtomicInt64, SyncCounter}
import std.unittest.*
import std.unittest.testmacro.*

private func boundTcp(engine: ProviderEngine, binding: ProviderBinding): TcpConnection {
    let views = engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 16, 4096))
    TcpConnection(IPSocketAddress("192.0.2.10", 41001), IPSocketAddress("192.0.2.11", 41002), views)
}

// The provider hands off the actual admitted Close. The test completes it only
// after observing the first stop and all competing calls; no timer drives the race.
private class HeldTcpRelease <: ProviderBinding & AttachedProvider {
    private var owner: ?ProviderHost = None
    private var closeRequest: ?AdmittedRequest = None
    private let entered = SyncCounter(1)
    private let onDetach: () -> Unit
    private var reading: ?(AdmittedRequest, RegistrationToken) = None
    let readStopped = SyncCounter(1)
    let closes = AtomicInt64(0)
    let shutdowns = AtomicInt64(0)
    let dataCalls = AtomicInt64(0)
    let received = [0u8]

    init(onDetach!: () -> Unit = { => () }) { this.onDetach = onDetach }

    public func attach(host: ProviderHost): AttachedProvider {
        owner = Some(host)
        this
    }

    public func invoke(request: AdmittedRequest): Unit {
        if (let OperationRequest.Close <- request.request) {
            closes.fetchAdd(1)
            closeRequest = Some(request)
            entered.dec()
            return
        }
        dataCalls.fetchAdd(1)
        if (let OperationRequest.ReadSeq(_, _) <- request.request) {
            let token = request.context.stop.register({ => readStopped.dec() })
            reading = Some((request, token))
            return
        }
        if (let OperationRequest.WriteSeq(bytes) <- request.request) {
            received[0] = bytes[0]
            owner.getOrThrow().publish(request.admission, Completion(0, transferred: 1, value: 1), true)
            return
        }
        owner.getOrThrow().publish(request.admission, Completion(0, raised: Some(
            IllegalStateException("Unexpected data dispatch"))), true)
    }

    func finishRead(): Unit {
        let (read, token) = reading.getOrThrow()
        read.context.stop.unregister(token)
        let host = owner.getOrThrow()
        let result = host.decideBeforeDelegation(read.admission, Completion(0))
        reading = None
        host.publish(read.admission, result, true)
    }

    func waitForRelease(): StopContext {
        entered.waitUntilZero(timeout: 5 * Duration.second)
        closeRequest.getOrThrow().context.stop
    }

    func finish(result: Completion): Unit {
        let request = closeRequest.getOrThrow()
        closeRequest = None
        owner.getOrThrow().publish(request.admission, result, true)
    }

    public func shutdown(): Unit {
        onDetach()
        owner = None
        shutdowns.fetchAdd(1)
    }
}

private func expectFenced(connection: TcpConnection, options: IOOptions): Unit {
    let input = [85u8]
    let read = @AssertThrows[IOException](connection.views.direct.reader.getOrThrow().read(input, options: options))
    let write = @AssertThrows[IOException](connection.views.async.writer.getOrThrow().write(ByteView("x"),
        options: options).await())
    @Expect(read.kind == IOErrorKind.Closed && read.transferred == 0 && input[0] == 85)
    @Expect(write.kind == IOErrorKind.Closed && write.transferred == 0)
}

@Test
func closingTcpRejectsPrecancelledLanesAndKeepsTheFirstIntent(): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), ManualClock())
    try {
        spawnScoped {
            for (abort in [false, true]) {
                let binding = HeldTcpRelease()
                let connection = boundTcp(engine, binding)
                let stream = connection.views.async
                let stop = CancellationSource()
                stop.cancel()
                let cancelled = IOOptions(token: stop.token)
                let untouched = @AssertThrows[IOException](stream.reader.getOrThrow().read([0u8], options: cancelled).await())
                @Expect(untouched.kind == IOErrorKind.Cancelled && !stream.isClosed())
                let first = if (abort) { stream.abort() } else { stream.close() }
                let state = binding.waitForRelease()
                try {
                    expectFenced(connection, cancelled)
                    @Expect(!first.isCompleted && !stream.isClosed())
                    @Expect(refEq(first, stream.close()))
                    @Expect(state.state().forbidsDrain, abort)
                    @Expect(match (state.state().termination) {
                        case Some(TerminationMode.Close) => !abort
                        case Some(TerminationMode.Abort) => abort
                        case _ => false
                    })
                } finally { binding.finish(Completion(0)) }
                first.await()
                stream.close().await()
                stream.abort().await()
                @Expect(stream.isClosed() && connection.views.direct.endpointRetirementConfirmed())
                @Expect(binding.dataCalls.load() == 0 && binding.closes.load() == 1 && binding.shutdowns.load() == 1)
                @Expect(connection.localAddress == IPSocketAddress("192.0.2.10", 41001))
                @Expect(connection.remoteAddress == IPSocketAddress("192.0.2.11", 41002))
            }
        }.await()
    } finally { engine.shutdown() }
}

private func requireStoppedClose(end: Operation<Unit>, kind: IOErrorKind, failed: Bool): Unit {
    let failure = @AssertThrows[IOException](end.await())
    @Expect(failure.kind == kind && failure.transferred == 0 && failure.nativeStatus == 0)
    let causes = failure.causes
    @Assert(causes.size, if (failed) { 2i64 } else { 1i64 })
    let stop = (causes[0] as IOException) ?? throw IllegalStateException("Missing close stop")
    @Expect(stop.kind == kind && stop.transferred == 0)
    if (failed) {
        let release = (causes[1] as IOException) ?? throw IllegalStateException("Missing release failure")
        @Expect(release.kind == IOErrorKind.Other && release.nativeStatus == 5 && release.transferred == 0)
    }
    @Expect(refEq(failure, @AssertThrows[IOException](end.await())))
}

private func checkLateRelease(clock: ManualClock, engine: ProviderEngine, deadline: Bool, failed: Bool): Unit {
    let binding = HeldTcpRelease()
    let connection = boundTcp(engine, binding)
    let stop = CancellationSource()
    let options = if (deadline) { IOOptions(deadline: clock.now() + Duration.second) }
        else { IOOptions(token: stop.token) }
    let kind = if (deadline) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled }
    let end = connection.views.async.close(options: options)
    let observed = binding.waitForRelease()
    try {
        @Expect(!observed.state().forbidsDrain)
        if (deadline) { clock.advance(Duration.second) } else { stop.cancel() }
        @Expect(observed.state().kind == Some(kind) && observed.state().forbidsDrain)
        @Expect(!end.isCompleted && !connection.views.direct.isClosed() && binding.shutdowns.load() == 0)
        @Expect(refEq(connection.views.async.close(), end))
        @Expect(@AssertThrows[IOException](boundTcp(engine, ScriptedRetirementBinding([]))).kind, IOErrorKind.Busy)
    } finally { binding.finish(Completion(if (failed) { 5i32 } else { 0i32 })) }
    requireStoppedClose(end, kind, failed)
    @Expect(connection.views.direct.isClosed() && clock.pending == 0)
    @Expect(connection.views.direct.endpointRetirementConfirmed(), !failed)
    connection.views.direct.close()
    connection.views.direct.abort()
    @Expect(binding.closes.load() == 1 && binding.shutdowns.load() == 1)
}

@Test
func callerStopForbidsDrainButCannotPublishBeforeLateRelease(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), clock)
    try {
        spawnScoped {
            for (deadline in [false, true]) {
                checkLateRelease(clock, engine, deadline, false)
                checkLateRelease(clock, engine, deadline, true)
            }
        }.await()
    } finally { engine.shutdown() }
}

@Test
func abortUpgradeRetainsCancellationAndLateFailureForSeparateObservers(): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), ManualClock())
    try {
        spawnScoped {
            let binding = HeldTcpRelease()
            let connection = boundTcp(engine, binding)
            let stop = CancellationSource()
            let first = connection.views.async.close(options: IOOptions(token: stop.token))
            let observed = binding.waitForRelease()
            let upgraded = try {
                stop.cancel()
                let abort = connection.views.async.abort()
                @Expect(!abort.isCompleted && !first.isCompleted && !connection.views.direct.isClosed())
                @Expect(match (observed.state().termination) { case Some(TerminationMode.Abort) => true; case _ => false })
                @Expect(refEq(abort, connection.views.async.close()))
                expectFenced(connection, IOOptions())
                abort
            } finally { binding.finish(Completion(5)) }
            requireStoppedClose(first, IOErrorKind.Cancelled, true)
            let release = @AssertThrows[IOException](upgraded.await())
            @Expect(release.kind == IOErrorKind.Other && release.nativeStatus == 5 && release.transferred == 0)
            @Expect(connection.views.direct.isClosed() && !connection.views.direct.endpointRetirementConfirmed())
            connection.views.direct.abort()
            connection.views.direct.close()
            @Expect(refEq(release, @AssertThrows[IOException](upgraded.await())))
            @Expect(binding.closes.load() == 1 && binding.shutdowns.load() == 1 && binding.dataCalls.load() == 0)
        }.await()
    } finally { engine.shutdown() }
}

private class RegistrationWindow <: Clock {
    let time = ManualClock()
    let installing = SyncCounter(1)
    let resume = SyncCounter(1)
    public func now(): MonotonicInstant { time.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        installing.dec()
        resume.waitUntilZero(timeout: 5 * Duration.second)
        time.scheduleWake(at, onDue)
    }
}

@Test
func precancelledRegistrationResumesOnlyAfterCloseOwnsTheBinding(): Unit {
    for (read in [true, false]) {
        let clock = RegistrationWindow()
        let engine = ProviderEngine(EngineLimits(4096, 2, 1), clock)
        try {
            spawnScoped {
                let binding = HeldTcpRelease()
                let connection = boundTcp(engine, binding)
                let stop = CancellationSource()
                stop.cancel()
                let options = IOOptions(token: stop.token, deadline: clock.now() + Duration.second)
                let waiting = spawnScoped {
                    let stream = connection.views.direct
                    if (read) { @AssertThrows[IOException](stream.reader.getOrThrow().read([0u8], options: options)) }
                    else { @AssertThrows[IOException](stream.writer.getOrThrow().write(ByteView("a"), options: options)) }
                }
                clock.installing.waitUntilZero(timeout: 5 * Duration.second)
                let end = connection.views.async.close()
                let context = try { binding.waitForRelease() } finally { clock.resume.dec() }
                try {
                    let error = waiting.await()
                    @Expect(error.kind == IOErrorKind.Closed && error.transferred == 0)
                    @Expect(!context.state().forbidsDrain && !end.isCompleted && binding.dataCalls.load() == 0)
                } finally { binding.finish(Completion(0)) }
                end.await()
                @Expect(clock.time.pending == 0 && binding.shutdowns.load() == 1 && binding.closes.load() == 1)
            }.await()
        } finally { engine.shutdown() }
    }
}

@Test
func abortAfterReleasePublicationJoinsWithoutRewritingGracefulClose(): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), ManualClock())
    let detaching = SyncCounter(1)
    let release = SyncCounter(1)
    let binding = HeldTcpRelease(onDetach: { =>
        detaching.dec()
        release.waitUntilZero(timeout: 5 * Duration.second)
    })
    try {
        spawnScoped {
            let connection = boundTcp(engine, binding)
            let close = connection.views.async.close()
            let before = binding.waitForRelease().state()
            binding.finish(Completion(0))
            detaching.waitUntilZero(timeout: 5 * Duration.second)
            let abort = try {
                let joining = connection.views.async.abort()
                @Expect(!joining.isCompleted && !close.isCompleted && !connection.views.direct.isClosed())
                @Expect(!before.forbidsDrain)
                joining
            } finally { release.dec() }
            close.await()
            abort.await()
            @Expect(connection.views.direct.endpointRetirementConfirmed())
            @Expect(binding.shutdowns.load() == 1 && binding.closes.load() == 1)
        }.await()
    } finally { engine.shutdown() }
}

@Test
func cancellationKeepsTheOtherLaneAndCloseKeepsItsGracefulIntent(): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), ManualClock())
    try {
        spawnScoped {
            for (cancel in [true, false]) {
                let binding = HeldTcpRelease()
                let stream = boundTcp(engine, binding).views
                let input = stream.async.reader.getOrThrow().read([0u8], options: IOOptions())
                try {
                    if (cancel) {
                        input.requestCancel()
                        binding.readStopped.waitUntilZero(timeout: 5 * Duration.second)
                        let count = stream.direct.writer.getOrThrow().write(ByteView("z"), options: IOOptions())
                        @Expect(count == 1 && binding.received[0] == b'z' && !input.isCompleted)
                    }
                } finally {
                    let end = stream.async.close()
                    if (!cancel) { binding.readStopped.waitUntilZero(timeout: 5 * Duration.second) }
                    binding.finishRead()
                    let context = binding.waitForRelease()
                    try {
                        let failure = @AssertThrows[IOException](input.await())
                        @Expect(failure.kind, if (cancel) { IOErrorKind.Cancelled } else { IOErrorKind.Closed })
                        @Expect(match (context.state().termination) {
                            case Some(TerminationMode.Close) => true
                            case _ => false
                        })
                        @Expect(!context.state().forbidsDrain && !end.isCompleted)
                    } finally { binding.finish(Completion(0)) }
                    end.await()
                }
                @Expect(binding.closes.load() == 1 && binding.shutdowns.load() == 1 && stream.direct.isClosed())
            }
        }.await()
    } finally { engine.shutdown() }
}

@Test
func pendingReadRetiresBeforeCloseUpgradeAndLateFailure(): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), ManualClock())
    try {
        spawnScoped {
            let binding = HeldTcpRelease()
            let connection = boundTcp(engine, binding)
            let stream = connection.views.async
            let reading = stream.reader.getOrThrow().read([0u8], options: IOOptions())
            let first = stream.close()
            binding.readStopped.waitUntilZero(timeout: 5 * Duration.second)
            let early = binding.closes.load() != 0 || first.isCompleted || reading.isCompleted
            binding.finishRead()
            let context = binding.waitForRelease()
            let abort = try {
                let upgrade = stream.abort()
                let read = @AssertThrows[IOException](reading.await())
                @Expect(!early && read.kind == IOErrorKind.Closed && read.transferred == 0)
                @Expect(!upgrade.isCompleted && !first.isCompleted && !stream.isClosed())
                @Expect(match (context.state().termination) { case Some(TerminationMode.Abort) => true; case _ => false })
                upgrade
            } finally { binding.finish(Completion(5)) }
            requireStoppedClose(first, IOErrorKind.Cancelled, true)
            @Expect(@AssertThrows[IOException](abort.await()).nativeStatus, 5)
            stream.close().await()
            @Expect(stream.isClosed() && binding.closes.load() == 1 && binding.shutdowns.load() == 1)
        }.await()
    } finally { engine.shutdown() }
}

@Test
func closeWaitsForStoppedReadAndCannotStealEarlierCancellation(): Unit {
    let engine = ProviderEngine(EngineLimits(4096, 2, 1), ManualClock())
    try {
        spawnScoped {
            for (cancel in [false, true]) {
                let binding = ScriptedRetirementBinding([42u8])
                let connection = boundTcp(engine, binding)
                let stream = connection.views.async
                let bytes = [0u8, 73u8]
                let reading = stream.reader.getOrThrow().read(bytes, options: IOOptions())
                binding.awaitStage(RetirementStage.Accepted)
                if (cancel) { reading.requestCancel() }
                let end = stream.close()
                binding.awaitStage(RetirementStage.Stopped)
                let reason = if (cancel) { IOErrorKind.Cancelled } else { IOErrorKind.Closed }
                let observed = binding.observedStop
                let notices = binding.stopNotifications
                let prefix = binding.publishLate()
                let premature = reading.isCompleted || end.isCompleted || binding.closeInvocations != 0
                binding.retire()
                @Expect(observed.getOrThrow().kind, Some(reason))
                @Expect(notices == 1 && prefix == 1 && !premature)
                let error = @AssertThrows[IOException](reading.await())
                @Expect(error.kind == reason && error.transferred == 1 && bytes == [42u8, 73u8])
                end.await()
                @Expect(stream.isClosed() && binding.closeInvocations == 1 && binding.shutdowns == 1)
                @Expect(!binding.hostHeld && !binding.borrowHeld)
            }
        }.await()
    } finally { engine.shutdown() }
}
