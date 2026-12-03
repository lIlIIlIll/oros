package oros_testing_example

import oros.concurrent.*
import oros.testing.ManualClock
import oros.time.{SystemClock, WakeToken}
import std.sync.{AtomicBool, AtomicInt64}
import std.time.MonoTime

/* Publish the logical thread with a lock-free handshake. Between enter() and
 * the call under observation the worker takes no lock and does not yield. */
private class PendingCall {
    private var worker: Option<Thread> = None
    private let entered = AtomicBool(false)

    func enter(): Unit {
        worker = Some(Thread.currentThread)
        entered.store(true)
    }

    func awaitPending(label: String): Unit {
        let limit = MonoTime.now() + Duration.second * 4
        while (MonoTime.now() < limit) {
            if (entered.load()) {
                if (let ThreadState.Pending <- worker.getOrThrow().state) { return }
            }
            sleep(Duration.millisecond)
        }
        throw IllegalStateException("No Pending witness: ${label}")
    }
}

private func limiterParking(): Unit {
    let limiter = Limiter(1)
    let held = limiter.acquire()
    let call = PendingCall()
    let waiter = spawn { call.enter(); limiter.acquire() }
    call.awaitPending("acquire with capacity held")
    require(limiter.available == 0 && limiter.tryAcquire().isNone(), "parked acquire spent capacity")
    held.close()
    let granted = waiter.get()
    require(!granted.isClosed() && limiter.available == 0 && limiter.tryAcquire().isNone(),
        "parked acquirer did not receive the sole permit")
    granted.close()
    require(limiter.available == 1, "parked acquirer did not return its permit")
    println("[limiter] acquire=Pending held=1 granted=1 available-after-close=1")
}

private func channelParking(): Unit {
    let channel = Channel<Int64>(1)
    channel.send(11)
    let full = PendingCall()
    let sender = spawn { full.enter(); channel.send(22) }
    full.awaitPending("send to full channel")
    require(channel.size == 1 && channel.receive() == Some(11), "parked send displaced the first value")
    sender.get()
    require(channel.receive() == Some(22), "parked sender lost its value")
    let empty = PendingCall()
    let receiver = spawn { empty.enter(); channel.receive() }
    empty.awaitPending("receive on empty channel")
    require(channel.size == 0 && !channel.isClosed, "pending receive changed the channel")
    channel.send(33)
    require(receiver.get() == Some(33) && channel.size == 0, "parked receiver did not consume the offered value")
    channel.close()
    println("[channel] full-send=Pending fifo=11,22 empty-receive=Pending delivered=33")

    let closing = Channel<Int64>(2)
    closing.send(41)
    closing.send(42)
    let blocked = PendingCall()
    let rejected = spawn {
        blocked.enter()
        try { closing.send(43); false } catch (_: IllegalStateException) { true }
    }
    blocked.awaitPending("send before close")
    closing.close()
    require(rejected.get() && closing.size == 2, "close admitted a parked sender or lost stock")
    require(closing.receive() == Some(41) && closing.receive() == Some(42) && closing.receive().isNone(),
        "closed channel did not drain its exact FIFO before end")
    println("[channel] close-full-send=Pending rejected=1 fifo=41,42,end")
}

private func awaitQuiet(token: WakeToken, release: Arrivals, exits: AtomicInt64): Unit {
    let call = PendingCall()
    let cancel = spawn {
        call.enter()
        token.cancelWake()
        exits.load()
    }
    call.awaitPending("cancelWake during callback")
    require(exits.load() == 0, "callback was not held")
    release.arrive()
    require(cancel.get() == 1, "cancelWake returned before the callback exited")
    token.cancelWake()
}

private func clockParking(): Unit {
    let system = SystemClock()
    let overdue = Arrivals()
    let lateCalls = AtomicInt64(0)
    let past = system.scheduleWake(system.now() - Duration.second, { =>
        lateCalls.fetchAdd(1)
        overdue.arrive()
    })
    overdue.awaitAll(1)
    past.cancelWake()
    require(lateCalls.load() == 1, "system clock missed or repeated an already-due wake")
    let suppressed = AtomicInt64(0)
    let future = system.now() + Duration.millisecond * 300
    let unused = system.scheduleWake(future, { => suppressed.fetchAdd(1); () })
    unused.cancelWake()
    require(system.now() < future, "future cancellation window missed")
    let due = future + Duration.millisecond * 10
    let entered = Arrivals()
    let release = Arrivals()
    let exits = AtomicInt64(0)
    let notEarly = AtomicBool(false)
    let alarm = system.scheduleWake(due, { =>
        notEarly.store(system.now() >= due)
        entered.arrive()
        release.awaitAll(1)
        exits.fetchAdd(1)
        ()
    })
    entered.awaitAll(1)
    awaitQuiet(alarm, release, exits)
    require(notEarly.load() && suppressed.load() == 0 && exits.load() == 1,
        "system alarm fired early, more than once, or after disarm")
    println("[system-clock] past=1 at-or-after-due=true disarmed-calls=0 running-cancel=Pending callback-exits=1")

    let manual = ManualClock()
    let start = Arrivals()
    let finish = Arrivals()
    let left = AtomicInt64(0)
    let token = manual.scheduleWake(manual.now() + Duration.second, { =>
        start.arrive()
        finish.awaitAll(1)
        left.fetchAdd(1)
        ()
    })
    let advance = spawn { manual.advance(Duration.second) }
    start.awaitAll(1)
    awaitQuiet(token, finish, left)
    advance.get()
    manual.advance(Duration.second)
    require(left.load() == 1 && manual.pending == 0, "claimed manual alarm did not retire exactly once")
    println("[manual-clock] running-cancel=Pending callback-exits=1 pending-after-advance=0")
}

private func rejectsRegistration(owner: TaskScope, calls: AtomicInt64): Bool {
    let registration = try {
        owner.registerRetirement({ => calls.fetchAdd(1); () })
    } catch (_: IllegalStateException) { return true }
    registration.retired()
    false
}

private func scopedOwnership(): Unit {
    let stopped = Arrivals()
    let lifetime = PendingCall()
    let drainRefused = AtomicBool(false)
    let sameDrainingOwner = AtomicBool(false)
    let drainCalls = AtomicInt64(0)
    let owed = Array<Option<RetirementRegistration>>(1, repeat: None)
    let outer = spawnScoped {
        let parent = TaskScope.current().getOrThrow()
        let inner = spawnScoped {
            let child = TaskScope.current().getOrThrow()
            require(!refEq(child, parent) && child.identity != parent.identity, "nested owner reused its parent")
            owed[0] = Some(child.registerRetirement({ =>
                /* Record the caller rather than prescribing which execution
                 * dispatches the stop. A draining receiver must always refuse. */
                if (let Some(current) <- TaskScope.current()) {
                    sameDrainingOwner.store(refEq(current, child))
                }
                drainRefused.store(rejectsRegistration(child, drainCalls))
                stopped.arrive()
            }))
            lifetime.enter()
            17
        }
        require(inner.await() == 17 && refEq(TaskScope.current().getOrThrow(), parent),
            "child retirement changed the resumed parent's identity or result")
        29
    }
    stopped.awaitAll(1)
    lifetime.awaitPending("nested child's exit awaiting retirement")
    owed[0].getOrThrow().retired()
    require(outer.await() == 29 && TaskScope.current().isNone(), "outer scope did not retire cleanly")
    require(drainRefused.load() && drainCalls.load() == 0, "exiting owner added a retirement responsibility")
    println("[scope] nested=distinct child-drain=Pending draining=denied same-owner=${sameDrainingOwner.load()} refused-calls=0 child-result=17 parent-restored=true parent-result=29")

    let active = Arrivals()
    let resume = Arrivals()
    let ownerBox = Array<Option<TaskScope>>(1, repeat: None)
    let denied = AtomicInt64(0)
    let delivered = AtomicInt64(0)
    let ownerTask = spawnScoped {
        let owner = TaskScope.current().getOrThrow()
        ownerBox[0] = Some(owner)
        active.arrive()
        resume.awaitAll(1)
        require(owner.isCancellationRequested, "owner did not see its pre-registration stop")
        let subscription = owner.registerRetirement({ => delivered.fetchAdd(1); () })
        let synchronous = delivered.load() == 1
        subscription.retired()
        synchronous
    }
    active.awaitAll(1)
    let held = ownerBox[0].getOrThrow()
    require(rejectsRegistration(held, denied), "uninstalled caller registered")
    require(spawnScoped { rejectsRegistration(held, denied) }.await(), "unrelated active scope registered")
    ownerTask.requestCancel()
    resume.arrive()
    require(ownerTask.await(), "stopped owner did not get the callback before registration returned")
    require(rejectsRegistration(held, denied) && denied.load() == 0 && delivered.load() == 1,
        "retired owner accepted work or a rejected registration was notified")
    println("[scope] owner-prestop=synchronous:1 uninstalled=denied foreign-active=denied retired=denied refused-calls=0")
}

func managedLifetimes(): Unit {
    limiterParking()
    channelParking()
    scopedOwnership()
    clockParking()
}
