package oros_testing_example

import oros.io.*
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.testing.{ManualClock, RetirementStage, ScriptedRetirementBinding, ScriptedRetirementException,
    scriptedRetirementCapabilities}
import std.core.Duration
import std.runtime.blackBox
import std.sync.Monitor

/*
 * Handoffs between the scoped owner and the driver, all latched.
 *
 * `bodyReturned` is opened by the owner immediately after its body ends, so the
 * driver can require that the scope's body is already gone before the drain is
 * expected to block. Whatever still keeps the scope alive at that point is the
 * admitted request's own retirement registration, not the owner's stack.
 */
class RetirementWindow {
    private let gate = Monitor()
    private var operation: Option<Operation<Int64>> = None
    private var releasing = false
    private var bodyDone = false
    private var endedValue = false

    func publish(handle: Operation<Int64>): Unit {
        synchronized(gate) {
            operation = Some(handle)
            gate.notifyAll()
        }
    }

    func waitOperation(): Operation<Int64> {
        synchronized(gate) {
            while (operation.isNone()) {
                if (!gate.wait(timeout: Duration.second * 5)) {
                    throw IllegalStateException("The scripted read was never dispatched")
                }
            }
            operation.getOrThrow()
        }
    }

    /*
     * Keeps the owner's body on its stack until the driver has observed the
     * live request. Without it the body could return before the first sample,
     * and the drain would start for the wrong reason.
     */
    func hold(): Unit {
        synchronized(gate) {
            while (!releasing) { gate.wait() }
        }
    }

    func release(): Unit {
        synchronized(gate) {
            releasing = true
            gate.notifyAll()
        }
    }

    func markBodyReturned(): Unit {
        synchronized(gate) {
            bodyDone = true
            gate.notifyAll()
        }
    }

    prop bodyReturned: Bool { get() { synchronized(gate) { bodyDone } } }

    func waitBodyReturned(): Unit {
        synchronized(gate) {
            while (!bodyDone) {
                if (!gate.wait(timeout: Duration.second * 5)) {
                    throw IllegalStateException("The owner body never returned")
                }
            }
        }
    }

    /* Opened by the joining scope once the owner scope's drain has returned. */
    func markEnded(): Unit {
        synchronized(gate) {
            endedValue = true
            gate.notifyAll()
        }
    }

    prop ended: Bool { get() { synchronized(gate) { endedValue } } }

    func waitEnded(): Unit {
        synchronized(gate) {
            while (!endedValue) {
                if (!gate.wait(timeout: Duration.second * 5)) {
                    throw IllegalStateException("The owner scope kept its admission registration")
                }
            }
        }
    }
}

/*
 * TEST-SUPPORT: a stop notification is neither a late result nor retirement.
 *
 * One real `ProviderEngine` binding is driven through the public
 * `ProviderBinding` / `ProviderHost` path. The stop arrives first, the provider
 * seals its exact borrowed prefix afterwards, and the admission's resources are
 * returned only by `authorityRetired`. The caller's array is inspected only
 * after the observation has been awaited, never while it is still borrowed.
 */
func scriptedLateRetirement(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let binding = ScriptedRetirementBinding([0x61, 0x62])
    let views = engine.bindStream(binding, scriptedRetirementCapabilities(8))
    let reader = views.async.reader.getOrThrow()
    let directReader = views.direct.reader.getOrThrow()
    let destination = Array<Byte>(4, repeat: 0x58)
    let window = RetirementWindow()

    require(binding.stage == RetirementStage.Attached, "attach is the first edge")
    require(binding.ordinaryRequests == 0, "no request before the first read")

    /*
     * The owner scope registers the read's retirement and then lets its handle
     * run away; `hold` keeps the body on its stack only until the live request
     * has been observed. After that return, the only thing that can still hold
     * the scope's drain is that retirement registration.
     */
    let owner = spawnScoped {
        window.publish(reader.read(destination, options: IOOptions()))
        window.hold()
        window.markBodyReturned()
        ()
    }
    let handle = window.waitOperation()
    require(binding.stage == RetirementStage.Accepted, "the read must be delegated and live")
    require(binding.ordinaryRequests == 1, "the first read is the one ordinary request")
    require(!handle.isCompleted, "a delegated request stays unpublished")

    /*
     * The joining scope turns the owner's completion into an observation. It
     * cannot finish while the owner scope still holds an admission seat.
     */
    let joiner = spawnScoped {
        owner.await()
        window.markEnded()
    }

    /*
     * Both refusal channels are separate and neither reaches the provider. The
     * Direct entry throws inside the call; Async returns an `Operation` that is
     * already completed with `Busy(0)`, so awaiting it fails without admitting
     * anything. This asserts the same read slot, not engine-wide credit.
     */
    let liveCompetitor = spawnScoped {
        expectIO(IOErrorKind.Busy, 0, { => directReader.read(destination, options: IOOptions()); () })
    }
    liveCompetitor.await()
    require(binding.ordinaryRequests == 1, "a refused competitor is not an ordinary request")

    let asyncCompetitor = spawnScoped {
        let refusedOperation = reader.read(destination, options: IOOptions())
        require(refusedOperation.isCompleted, "Async refusal is a completed failure Operation")
        expectIO(IOErrorKind.Busy, 0, { => refusedOperation.await(); () })
    }
    asyncCompetitor.await()
    require(binding.ordinaryRequests == 1, "an Async refusal never reaches the provider")

    /*
     * Let the owner's body return. Its drain now has exactly one remaining
     * reason to wait: the admitted request's retirement registration.
     */
    window.release()
    window.waitBodyReturned()
    require(!window.ended, "the drain must still be waiting on the admission registration")

    /* Scope drain now cancels the admitted request; its stop reaches the provider. */
    owner.requestCancel()
    binding.awaitStage(RetirementStage.Stopped)
    require(binding.stopNotifications == 1, "one stop notification per registration")
    let stop = binding.observedStop.getOrThrow()
    require(stop.kind == Some(IOErrorKind.Cancelled), "host stop class must reach the provider")
    /* §3.4: the first stop class always withdraws drain permission. */
    require(stop.forbidsDrain, "a stopped read may not drain")
    require(!handle.isCompleted, "a stop notification is not a result")
    require(!window.ended, "the scope must not exit on the stop alone")

    let stoppedCompetitor = spawnScoped {
        expectIO(IOErrorKind.Busy, 0, { => directReader.read(destination, options: IOOptions()); () })
    }
    stoppedCompetitor.await()
    require(binding.ordinaryRequests == 1, "a stop alone returns no admission resources")

    /* The late result: the script's exact prefix, sealed but still unobservable. */
    require(binding.publishLate() == 2, "the script reports its exact prefix")
    require(binding.stage == RetirementStage.Published, "publish seals exactly once")
    require(binding.publishedPrefix == 2, "the prefix is delivered before publish")
    require(!handle.isCompleted, "a sealed delegated result is not yet observable")
    require(!window.ended, "the scope must not exit on publish alone")

    let sealedCompetitor = spawnScoped {
        expectIO(IOErrorKind.Busy, 0, { => directReader.read(destination, options: IOOptions()); () })
    }
    sealedCompetitor.await()
    require(binding.ordinaryRequests == 1, "publish alone returns no admission resources")

    /* Retirement returns the admission's resources and makes the result visible. */
    binding.retire()
    require(binding.stage == RetirementStage.Retired, "retirement follows the seal")
    expectIO(IOErrorKind.Cancelled, 2, { => handle.await(); () })
    /* Only now is the borrow retired, so only now may the caller read it back. */
    requireBytes(destination, [0x61, 0x62, 0x58, 0x58],
        "the exact prefix is delivered and the tail is untouched")
    window.waitEnded()
    owner.await()
    joiner.await()

    /*
     * The admitted capacity, not the array length, bounds the borrow: the
     * script is longer than the admission and the array is larger still, so a
     * correct provider copies only `min(prefix, capacity)` and publishes it.
     */
    let bounded = ScriptedRetirementBinding([0x61, 0x62, 0x63])
    let boundedViews = engine.bindStream(bounded, scriptedRetirementCapabilities(2))
    let boundedReader = boundedViews.async.reader.getOrThrow()
    let wide = Array<Byte>(8, repeat: 0x58)
    let boundedWindow = RetirementWindow()
    let boundedOwner = spawnScoped {
        boundedWindow.publish(boundedReader.read(wide, options: IOOptions()))
        boundedWindow.hold()
        boundedWindow.markBodyReturned()
        ()
    }
    let boundedHandle = boundedWindow.waitOperation()
    bounded.awaitStage(RetirementStage.Accepted)
    require(bounded.admittedCapacity == 2, "the admission carries its own capacity")
    boundedWindow.release()
    boundedWindow.waitBodyReturned()

    let boundedJoiner = spawnScoped {
        boundedOwner.await()
        boundedWindow.markEnded()
    }

    boundedOwner.requestCancel()
    bounded.awaitStage(RetirementStage.Stopped)
    require(bounded.publishLate() == 2, "the copy is bounded by the admitted capacity")
    require(boundedHandle.isCompleted == false, "the bounded record is still sealed, not observable")
    bounded.retire()
    expectIO(IOErrorKind.Cancelled, 2, { => boundedHandle.await(); () })
    /* Capacity 2 of a larger array: bytes past the borrow were never written. */
    requireBytes(wide, [0x61, 0x62, 0x58, 0x58, 0x58, 0x58, 0x58, 0x58],
        "no byte past the admitted capacity is touched")
    boundedWindow.waitEnded()
    boundedOwner.await()
    boundedJoiner.await()

    /*
     * The slot is reusable, and the one-shot script answers the later request
     * with its own explicit "script exhausted" failure. That is neither source
     * EOF nor a data result, so a successor cannot be confused with either.
     */
    let successor = spawnScoped {
        expectIO(IOErrorKind.Other, 0, { => reader.read(destination, options: IOOptions()).await(); () })
    }
    successor.await()
    require(binding.ordinaryRequests == 2, "the successor is a real dispatch after retirement")

    /*
     * Nothing that happened after the first stop rewrote the class it latched:
     * the repeated observation of a settled request is still the same stop.
     */
    let residual = binding.observedStop.getOrThrow()
    require(residual.kind == Some(IOErrorKind.Cancelled), "a later stop must not rewrite the first class")
    require(binding.stopNotifications == 1, "a settled request receives no second stop notification")

    engine.shutdown()
    require(views.direct.isClosed(), "shutdown closes the binding")
    require(binding.closeInvocations == 1, "shutdown detaches through the reserved close")
    require(binding.shutdowns == 1, "the adapter is shut down once")
}

/*
 * Counts arrivals so a test can require that a concurrent attempt has really
 * been made before it releases the attempt it is holding.
 */
class Arrivals {
    private let gate = Monitor()
    private var waiting: Int64 = 0

    func arrive(): Unit {
        synchronized(gate) {
            waiting++
            gate.notifyAll()
        }
    }

    func awaitAll(count: Int64): Unit {
        synchronized(gate) {
            while (waiting < count) {
                if (!gate.wait(timeout: Duration.second * 5)) {
                    throw IllegalStateException("Racers never arrived")
                }
            }
        }
    }
}

/* True when this caller sealed the record; false when it lost the claim. */
func tryPublish(binding: ScriptedRetirementBinding): Bool {
    try {
        binding.publishLate() == 3
    } catch (_: ScriptedRetirementException) {
        false
    }
}

/* True when this caller performed the retirement; false when it lost. */
func tryRetire(binding: ScriptedRetirementBinding): Bool {
    try {
        binding.retire()
        true
    } catch (_: ScriptedRetirementException) {
        false
    }
}

/*
 * TEST-SUPPORT: the two owner edges are exclusive under real contention.
 *
 * Two tasks race `publishLate` and then two race `retire`. Each edge is claimed
 * atomically, so exactly one caller seals and one retires; the losers fail with
 * the script's own error and change nothing observable.
 */
func scriptedRetirementContention(): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), ManualClock())
    let binding = ScriptedRetirementBinding([0x61, 0x62, 0x63])
    let views = engine.bindStream(binding, scriptedRetirementCapabilities(8))
    let reader = views.async.reader.getOrThrow()
    let destination = Array<Byte>(4, repeat: 0x58)
    let window = RetirementWindow()

    let owner = spawnScoped {
        window.publish(reader.read(destination, options: IOOptions()))
        window.hold()
        window.markBodyReturned()
        ()
    }
    let handle = window.waitOperation()
    binding.awaitStage(RetirementStage.Accepted)
    window.release()
    window.waitBodyReturned()

    /* Observes the owner scope's completion from outside, as in the first case. */
    let joiner = spawnScoped {
        owner.await()
        window.markEnded()
    }

    owner.requestCancel()
    binding.awaitStage(RetirementStage.Stopped)

    /*
     * The winner is held inside its claim until the loser has really attempted
     * and been refused there. Waiting for the attempt, not for a timer, is what
     * makes the negative exact: the loser observes an in-progress claim instead
     * of a stage the winner has already committed.
     */
    let winnerInside = Arrivals()
    let loserAttempted = Arrivals()
    binding.armClaimBarrier({ =>
        winnerInside.arrive()
        loserAttempted.awaitAll(1)
    })
    let publishWinner = spawnScoped { tryPublish(binding) }
    let publishLoser = spawnScoped {
        winnerInside.awaitAll(1)
        let refused = !tryPublish(binding)
        loserAttempted.arrive()
        refused
    }
    let sealedA = publishWinner.await()
    let sealedB = publishLoser.await()
    require(sealedA && sealedB, "one seal wins, the other is refused")
    require(binding.publishClaimRejections == 1, "the losing seal is refused at the claim")
    require(binding.stage == RetirementStage.Published, "one seal is public")
    require(binding.publishedPrefix == 3, "the sealed prefix is committed once")
    require(!handle.isCompleted, "a sealed delegated result is still unobservable")

    /*
     * The same contention for `retire`. The winner is held in its claim until
     * the loser's attempt has been refused, so both outcomes are attributable.
     */
    let retireInside = Arrivals()
    let retireAttempted = Arrivals()
    binding.armClaimBarrier({ =>
        retireInside.arrive()
        retireAttempted.awaitAll(1)
    })
    let retireWinner = spawnScoped { tryRetire(binding) }
    let retireLoser = spawnScoped {
        retireInside.awaitAll(1)
        let refused = !tryRetire(binding)
        retireAttempted.arrive()
        refused
    }
    let retiredA = retireWinner.await()
    let retiredB = retireLoser.await()
    require(retiredA && retiredB, "one retirement wins, the other is refused")
    require(binding.retireClaimRejections == 1, "the losing retire is refused at the claim")
    require(binding.stage == RetirementStage.Retired, "retirement is public once")
    /* §3.9: retirement drops the host chain and the borrowed array. */
    require(!binding.hostHeld, "a retired script keeps no host chain")
    require(!binding.borrowHeld, "a retired script keeps no borrowed buffer")

    expectIO(IOErrorKind.Cancelled, 3, { => handle.await(); () })
    requireBytes(destination, [0x61, 0x62, 0x63, 0x58], "the exact prefix is visible after retirement")
    window.waitEnded()
    owner.await()
    joiner.await()

    /* A second seal or retirement after the fact is refused, not replayed. */
    var replayed = false
    try {
        binding.publishLate()
    } catch (_: ScriptedRetirementException) {
        replayed = true
    }
    require(replayed, "publishLate must not replay a sealed record")
    var retiredAgain = false
    try {
        binding.retire()
    } catch (_: ScriptedRetirementException) {
        retiredAgain = true
    }
    require(retiredAgain, "retire must not run twice")

    engine.shutdown()
    require(views.direct.isClosed(), "shutdown still closes a retired binding")
}

/* Allocate no storage: impossible array size yields the SDK's concrete Error. */
private func scriptedProgramError(): OutOfMemoryError {
    try {
        let count = blackBox(Array<Byte>(Int64.Max, repeat: 0)).size
        throw IllegalStateException("Expected an allocation Error, got ${count} bytes")
    } catch (e: OutOfMemoryError) {
        e
    }
}

func edgeDelegationFailure(): Unit {
    let exception = IllegalStateException("scripted pre-delegation exception")
    checkDelegationFailure(exception, { => throw exception })
    let error = scriptedProgramError()
    checkDelegationFailure(error, { => throw error })
}

private func checkDelegationFailure(expected: Object, fail: () -> Unit): Unit {
    /* Exactly one request's byte reservation and one completion credit. */
    let engine = ProviderEngine(EngineLimits(4096, 1, 1), ManualClock())
    let binding = ScriptedRetirementBinding([0x61])
    let views = engine.bindStream(binding, scriptedRetirementCapabilities(8))
    let reader = views.async.reader.getOrThrow()
    let destination = Array<Byte>(4, repeat: 0x58)
    let source = CancellationSource()
    let announced = Arrivals()
    let observed = Arrivals()
    let task = Array<Option<Thread>>(1, repeat: None)
    let observer = spawn {
        task[0] = Some(Thread.currentThread)
        announced.arrive()
        binding.awaitStage(RetirementStage.Delegating)
        observed.arrive()
    }
    announced.awaitAll(1)
    var parked = false
    for (_ in 0..2000) {
        if (let ThreadState.Pending <- task[0].getOrThrow().state) { parked = true; break }
        sleep(Duration.millisecond)
    }
    require(parked, "observer never suspended while waiting for Delegating")
    binding.armBeforeDelegate({ =>
        observed.awaitAll(1)
        /* The synchronous notification proves registration predates this hook. */
        source.cancel()
        fail()
    })

    let preserved = spawnScoped {
        let operation = reader.read(destination, options: IOOptions(token: source.token))
        require(operation.isCompleted, "pre-delegation failure settled through the host")
        try {
            operation.await()
            false
        } catch (e: Exception) {
            refEq(e, expected)
        } catch (e: Error) {
            refEq(e, expected)
        }
    }.await()
    observer.get()
    require(preserved, "the caller observes the original fault even when stop was already latched")
    require(binding.stopNotifications == 1 && binding.observedStop.getOrThrow().kind == Some(IOErrorKind.Cancelled),
        "the installed registration saw cancellation before delegation")
    require(binding.stage == RetirementStage.Abandoned && !binding.hostHeld && !binding.borrowHeld,
        "abandonment released the host and caller buffer")
    requireBytes(destination, [0x58, 0x58, 0x58, 0x58], "the failed read did not touch the destination")

    spawnScoped {
        expectIO(IOErrorKind.Other, 0, { => reader.read(destination, options: IOOptions()).await(); () })
    }.await()
    require(binding.ordinaryRequests == 2, "the next read reused the slot and exact host quota")
    engine.shutdown()
    require(views.direct.isClosed(), "shutdown closes the abandoned binding")
}

/*
 * TEST-SUPPORT: a barrier that throws leaves the edge retryable. It runs before
 * the registration is retired, the borrow is written and the host is called.
 */
func edgeBarrierRecovery(): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), ManualClock())
    let binding = ScriptedRetirementBinding([0x61, 0x62])
    let views = engine.bindStream(binding, scriptedRetirementCapabilities(8))
    let reader = views.async.reader.getOrThrow()
    let destination = Array<Byte>(4, repeat: 0x58)
    let window = RetirementWindow()

    let owner = spawnScoped {
        window.publish(reader.read(destination, options: IOOptions()))
        window.hold()
        window.markBodyReturned()
        ()
    }
    let handle = window.waitOperation()
    binding.awaitStage(RetirementStage.Accepted)
    window.release()
    window.waitBodyReturned()
    let joiner = spawnScoped {
        owner.await()
        window.markEnded()
    }
    owner.requestCancel()
    binding.awaitStage(RetirementStage.Stopped)

    let barrierFailure = IllegalStateException("scripted barrier failure")
    binding.armClaimBarrier({ => throw barrierFailure })
    var sawBarrierFailure = false
    try {
        binding.publishLate()
    } catch (e: IllegalStateException) {
        sawBarrierFailure = refEq(e, barrierFailure)
    }
    require(sawBarrierFailure, "the barrier's own failure reaches the caller")
    require(binding.stage == RetirementStage.Stopped, "a failed barrier seals nothing")
    require(binding.borrowHeld, "a failed barrier keeps the borrow for the retry")

    require(binding.publishLate() == 2, "the retry seals the same registration")
    require(binding.stage == RetirementStage.Published, "the retry publishes exactly once")

    binding.armClaimBarrier({ => throw barrierFailure })
    var sawRetireFailure = false
    try {
        binding.retire()
    } catch (e: IllegalStateException) {
        sawRetireFailure = refEq(e, barrierFailure)
    }
    require(sawRetireFailure, "the retirement barrier's failure reaches the caller")
    require(binding.stage == RetirementStage.Published, "a failed retirement returns nothing")
    binding.retire()
    require(binding.stage == RetirementStage.Retired, "the retried retirement completes")

    expectIO(IOErrorKind.Cancelled, 2, { => handle.await(); () })
    window.waitEnded()
    owner.await()
    joiner.await()
    engine.shutdown()
}

/*
 * TEST-SUPPORT: unreachable waits fail fast, and an unused binding that is
 * detached is a definite terminal state with its host released.
 */
func edgeTerminalStates(): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), ManualClock())
    let binding = ScriptedRetirementBinding([0x61])
    let views = engine.bindStream(binding, scriptedRetirementCapabilities(8))
    let reader = views.async.reader.getOrThrow()
    let destination = Array<Byte>(4, repeat: 0x58)
    require(binding.stage == RetirementStage.Attached, "an unused binding is attached")

    /*
     * Once a request is owned, `Abandoned` is unreachable, so waiting for it
     * must fail at once instead of sleeping.
     */
    let window = RetirementWindow()
    let owner = spawnScoped {
        window.publish(reader.read(destination, options: IOOptions()))
        window.hold()
        window.markBodyReturned()
        ()
    }
    let handle = window.waitOperation()
    binding.awaitStage(RetirementStage.Accepted)
    var abandonedRefused = false
    try {
        binding.awaitStage(RetirementStage.Abandoned)
    } catch (_: ScriptedRetirementException) {
        abandonedRefused = true
    }
    require(abandonedRefused, "Abandoned is refused once a request is owned")
    require(binding.stage == RetirementStage.Accepted, "the refused wait changed no state")

    /* A stage already reached is a valid observation. */
    binding.awaitStage(RetirementStage.Attached)

    window.release()
    binding.awaitStage(RetirementStage.Stopped)
    binding.publishLate()
    binding.retire()
    expectIO(IOErrorKind.Cancelled, 1, { => handle.await(); () })
    owner.await()

    /* From a retired script, a stage that can no longer happen fails fast. */
    var retiredRefused = false
    try {
        binding.awaitStage(RetirementStage.Abandoned)
    } catch (_: ScriptedRetirementException) {
        retiredRefused = true
    }
    require(retiredRefused, "Abandoned stays refused after retirement")

    /* A second, unused binding reaches its terminal state on detach. */
    let unused = ScriptedRetirementBinding([0x61])
    let unusedViews = engine.bindStream(unused, scriptedRetirementCapabilities(8))
    require(unused.stage == RetirementStage.Attached, "the second binding is attached")
    engine.shutdown()
    require(unused.stage == RetirementStage.Abandoned, "detaching an unused binding is terminal")
    require(!unused.hostHeld, "a detached unused binding released its host")
    require(unusedViews.direct.isClosed(), "the unused binding is closed")
    require(views.direct.isClosed(), "the retired binding is closed")
}

/*
 * TEST-SUPPORT: an exhausted request is settled by the host, so a stop that
 * wins first is the published result, not the script's own candidate.
 */
func edgeExhaustedStop(): Unit {
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), ManualClock())
    let binding = ScriptedRetirementBinding([0x61])
    let views = engine.bindStream(binding, scriptedRetirementCapabilities(8))
    let reader = views.async.reader.getOrThrow()
    let destination = Array<Byte>(4, repeat: 0x58)
    let window = RetirementWindow()

    /* First generation: delegated, stopped, sealed and retired. */
    let owner = spawnScoped {
        window.publish(reader.read(destination, options: IOOptions()))
        window.hold()
        window.markBodyReturned()
        ()
    }
    let handle = window.waitOperation()
    binding.awaitStage(RetirementStage.Accepted)
    window.release()
    window.waitBodyReturned()
    let joiner = spawnScoped {
        owner.await()
        window.markEnded()
    }
    owner.requestCancel()
    binding.awaitStage(RetirementStage.Stopped)
    binding.publishLate()
    binding.retire()
    expectIO(IOErrorKind.Cancelled, 1, { => handle.await(); () })
    window.waitEnded()
    owner.await()
    joiner.await()

    /*
     * Second generation is the exhausted one. Its own pre-decision seam
     * cancels it after admission, so the host must publish the stop.
     */
    let source = CancellationSource()
    binding.armBeforeDecision({ => source.cancel() })
    let observed = spawnScoped {
        try {
            reader.read(destination, options: IOOptions(token: source.token)).await()
            None<IOErrorKind>
        } catch (e: IOException) {
            Some(e.kind)
        }
    }
    require(observed.await() == Some(IOErrorKind.Cancelled),
        "the stop wins over the exhausted candidate")
    require(binding.ordinaryRequests == 2, "the exhausted read was dispatched, not refused")
    engine.shutdown()
    require(views.direct.isClosed(), "shutdown closes the exhausted binding")
}
