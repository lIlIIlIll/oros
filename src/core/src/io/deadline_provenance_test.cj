package oros.io

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import std.collection.ArrayList
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.sync.{AtomicBool, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class SingleDeadlineWake <: WakeToken {
    private var notify: ?() -> Unit

    init(notify: () -> Unit) { this.notify = Some(notify) }

    public func cancelWake(): Unit { notify = None }

    func fire(): Unit {
        let action = notify
        cancelWake()
        if (let Some(run) <- action) { run() }
    }
}

// Wakes at an equal deadline fire in their registration order on the driver.
@When[test]
private class DeadlineTestClock <: Clock {
    private var current = SystemClock().now()
    private let pending = ArrayList<(MonotonicInstant, SingleDeadlineWake)>()

    public func now(): MonotonicInstant { current }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        @Assert(at > current)
        let wake = SingleDeadlineWake(onDue)
        pending.add((at, wake))
        wake
    }

    func advance(by: Duration): Unit {
        current = current + by
        var index: Int64 = 0
        while (index < pending.size) {
            let (at, wake) = pending[index]
            if (at <= current) {
                let _ = pending.remove(at: index)
                wake.fire()
            } else { index++ }
        }
    }
}

@When[test]
@Test
func onlyTheWinningDeadlineSurvivesMergedOptionsAndTransferProjection(): Unit {
    let clock = DeadlineTestClock()
    let now = clock.now()
    let early = IOOptions(deadline: Some(now + Duration.second)).trackingDeadline()
    let tie = IOOptions(deadline: early.deadline).trackingDeadline()
    let late = IOOptions(deadline: Some(now + 2 * Duration.second)).trackingDeadline()
    let superseded = late.withEarlierDeadline(now + Duration.second)
    clock.advance(Duration.second)
    early.withAdditionalBudget(tie, clock) { joined =>
        let failure = @AssertThrows[IOException](joined.checkActive(clock))
        @Expect(early.deadlineCaused(failure) && !tie.deadlineCaused(failure))
    }
    late.withAdditionalBudget(early, clock) { joined =>
        let original = @AssertThrows[IOException](joined.checkActive(clock))
        let projected = original.rebasedTransfer(7)
        @Expect(projected.transferred == 7 && refEq(projected.causes[0], original))
        @Expect(early.deadlineCaused(projected) && !late.deadlineCaused(projected))
        @Expect(!early.deadlineCaused(IOException(IOErrorKind.Other, 0, causes: [original])))
    }
    let failure = @AssertThrows[IOException](superseded.checkActive(clock))
    @Expect(failure.kind == IOErrorKind.TimedOut && !late.deadlineCaused(failure))
}

@When[test]
@Test
func trackedExpiryBeforeAdmissionPreservesZeroProgressAndSkipsDispatch(): Unit {
    let clock = DeadlineTestClock()
    let engine = ProviderEngine(EngineLimits(4096, 1, 1), clock)
    let binding = AuthorityBoundaryTestBinding()
    let writer = engine.bindStream(binding, terminalSequenceCapabilities()).async.writer.getOrThrow()
    let options = IOOptions(deadline: Some(clock.now())).trackingDeadline()
    try {
        spawnScoped {
            let error = @AssertThrows[IOException](writer.write(ByteView("wire"), options: options).await())
            @Expect(options.deadlineCaused(error) && error.transferred == 0 && binding.dataCallCount == 0)
        }.await()
    } finally { engine.shutdown() }
}

@When[test]
@Test
func delegatedDeadlineWinnerKeepsExactProgressButRejectedOfferDoesNotRelabelNativeFailure(): Unit {
    for (accepted in [true, false]) {
        let clock = DeadlineTestClock()
        let engine = ProviderEngine(EngineLimits(4096, 1, 1), clock)
        let binding = AuthorityBoundaryTestBinding(acceptsStop: accepted)
        let writer = engine.bindStream(binding, terminalSequenceCapabilities()).async.writer.getOrThrow()
        let options = IOOptions(deadline: Some(clock.now() + Duration.second)).trackingDeadline()
        try {
            spawnScoped {
                let operation = writer.write(ByteView("wire"), options: options)
                clock.advance(Duration.second)
                binding.publishFirst(result: Completion(IOErrorKind.TimedOut.statusCode, transferred: 2))
                binding.retireFirst()
                let failure = @AssertThrows[IOException](operation.await())
                @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 2)
                @Expect(options.deadlineCaused(failure), accepted)
                @Expect(writer.write(ByteView("!"), options: IOOptions()).await(), 1)
            }.await()
        } finally { engine.shutdown() }
    }
}

@When[test]
@Test
func composedExactWriteForwardsTheFirstDeadlineOfferWithTheNativePrefix(): Unit {
    for ((accepted, nativeKind) in [(true, IOErrorKind.TimedOut), (false, IOErrorKind.TimedOut),
        (false, IOErrorKind.BrokenPipe)]) {
        let clock = DeadlineTestClock()
        let engine = ProviderEngine(EngineLimits(4096, 1, 1), clock)
        let binding = AuthorityBoundaryTestBinding(acceptsStop: accepted)
        let writer = engine.bindStream(binding, terminalSequenceCapabilities()).async.writer.getOrThrow()
        let options = IOOptions(deadline: Some(clock.now() + Duration.second)).trackingDeadline()
        try {
            spawnScoped {
                let failure = @AssertThrows[IOException](composeDirect(clock, options, { call =>
                    runToolWriteAll(call, ByteView("wire"), { remaining =>
                        let pending = writer.write(remaining, options: call.options)
                        // The outer wake was registered first. The delegated
                        // child must not reinterpret the later native status.
                        clock.advance(Duration.second)
                        binding.publishFirst(result: Completion.forIOFailure(nativeKind.statusCode, 2, nativeStatus: 32))
                        binding.retireFirst()
                        pending.await()
                    })
                }))
                @Expect(failure.kind == nativeKind && failure.transferred == 2 && failure.nativeStatus == 32)
                @Expect(options.deadlineCaused(failure), accepted)
                @Expect(writer.write(ByteView("!"), options: IOOptions()).await(), 1)
            }.await()
        } finally { engine.shutdown() }
    }
}

@When[test]
@Test
func deadlineWakeAuthenticatesTheRegisteredScopeNotTheAlarmDriver(): Unit {
    for (cancelOwner in [false, true]) {
        let clock = DeadlineTestClock()
        let options = IOOptions(deadline: Some(clock.now() + Duration.second)).trackingDeadline()
        let fired = AtomicBool(false)
        let registered = AtomicBool(false)
        let finish = AtomicBool(false)
        let driving = AtomicBool(false)
        let gate = Monitor()
        let owner = spawnScoped {
            let wake = options.scheduleTrackedDeadline(clock, { error => fired.store(options.deadlineCaused(error)) })
            try {
                synchronized(gate) {
                    registered.store(true)
                    gate.notifyAll()
                    while (!finish.load()) { gate.wait() }
                }
            } finally { wake.getOrThrow().cancelWake() }
        }
        synchronized(gate) { while (!registered.load()) { gate.wait() } }
        try {
            if (cancelOwner) {
                owner.requestCancel()
                clock.advance(Duration.second)
            } else {
                let driver = spawnScoped {
                    synchronized(gate) {
                        driving.store(true)
                        gate.notifyAll()
                        while (driving.load()) { gate.wait() }
                    }
                    clock.advance(Duration.second)
                }
                synchronized(gate) { while (!driving.load()) { gate.wait() } }
                driver.requestCancel()
                synchronized(gate) { driving.store(false); gate.notifyAll() }
                driver.await()
            }
            @Expect(fired.load(), !cancelOwner)
        } finally {
            synchronized(gate) { finish.store(true); gate.notifyAll() }
            owner.await()
        }
    }
}
