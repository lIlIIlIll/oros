package oros_concurrent_example

import oros.concurrent.*
import std.collection.ArrayList
import std.core.Duration
import std.sync.Monitor
import std.time.MonoTime

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

class Latch {
    private let gate = Monitor()
    private var open = false

    func isOpen(): Bool { synchronized(gate) { open } }

    func set(): Unit { synchronized(gate) { open = true; gate.notifyAll() } }

    /* Bounded wait so a broken implementation fails the assertion, not the run. */
    func awaitOpen(): Bool {
        synchronized(gate) {
            let deadline = MonoTime.now() + Duration.second * 5
            while (!open) {
                let left = deadline - MonoTime.now()
                if (left <= Duration.Zero) { return false }
                gate.wait(timeout: left)
            }
            true
        }
    }

    func wait(): Unit {
        synchronized(gate) {
            while (!open) { gate.wait() }
        }
    }
}

/* Cancellation ordering: already-requested delivery, then silent unsubscribe. */
func cancellation(): Unit {
    let source = CancellationSource()
    require(!source.token.isCancellationRequested, "fresh token reports cancellation")
    source.cancel()
    require(source.token.isCancellationRequested, "cancel did not latch")
    let after = Delivered()
    let late = source.token.subscribe({ => after.bump() })
    require(after.value == 1, "subscribe after cancel did not deliver before returning")
    late.unsubscribe()
    require(after.value == 1, "unsubscribe changed a completed delivery")
    source.cancel()
    require(after.value == 1, "repeated cancel delivered again")

    let quiet = CancellationSource()
    let unclaimed = Delivered()
    let registration = quiet.token.subscribe({ => unclaimed.bump() })
    registration.unsubscribe()
    quiet.cancel()
    require(unclaimed.value == 0, "unsubscribe did not suppress an unclaimed callback")

    let none = CancellationToken.none
    require(!none.isCancellationRequested, "none reports cancellation")
    let unused = none.subscribe({ => unclaimed.bump() })
    unused.unsubscribe()
    require(unclaimed.value == 0, "none delivered")
}

func splitCancellationPublication(): Unit {
    let source = CancellationSource()
    let ticket: CancellationPublication = source.preparePublication()
    let skipped = Delivered()
    let retained = Delivered()
    let entered = Latch()
    let release = Latch()
    let primary = IllegalStateException("known callback failure")
    let old = source.token.subscribe({ => skipped.bump() })
    let _ = source.token.subscribe({ =>
        source.cancel()
        ticket.deliver()
        entered.set()
        release.wait()
        throw primary
    })
    let _ = source.token.subscribe({ => retained.bump() })
    require(!source.token.isCancellationRequested, "preparation changed the original token")
    require(ticket.publish(), "split publication did not win")
    require(source.token.isCancellationRequested && skipped.value == 0 && !entered.isOpen(),
        "publication failed to latch or ran pending callbacks under the publisher")
    let late = source.token.subscribe({ => retained.bump() })
    require(retained.value == 1, "late subscribe did not run inline")
    late.unsubscribe()
    old.unsubscribe()
    source.cancel()
    require(!ticket.publish() && retained.value == 1 && !entered.isOpen(), "rival stole or re-published delivery")
    let owner = spawn {
        try { ticket.deliver(); false }
        catch (failure: IllegalStateException) { refEq(failure, primary) }
    }
    try {
        require(entered.awaitOpen(), "original callback did not enter")
        let joining = spawn { ticket.deliver() }
        joining.get(Duration.second)
        require(retained.value == 1, "later callback ran ahead of the original")
    } finally { release.set() }
    require(owner.get(Duration.second) && retained.value == 2 && skipped.value == 0,
        "delivery lost its original failure, ran an unsubscribed callback or skipped a successor")
}

func ordinaryCancellationBeatsPreparedTicket(): Unit {
    let source = CancellationSource()
    let ticket = source.preparePublication()
    let calls = Delivered()
    let _ = source.token.subscribe({ => calls.bump() })
    source.cancel()
    require(!ticket.publish() && calls.value == 1, "an unused ticket interfered with ordinary cancellation")
    var rejected = false
    try { ticket.deliver() }
    catch (_: IllegalStateException) { rejected = true }
    require(rejected && calls.value == 1, "a losing ticket delivered or accepted delivery")
}

class Delivered {
    private let gate = Monitor()
    private var count: Int64 = 0
    func bump(): Unit { synchronized(gate) { count++ } }
    prop value: Int64 { get() { synchronized(gate) { count } } }
}

/*
 * Scope identity and registration isolation. The registration is retired from
 * outside the body, so awaiting the task afterwards cannot deadlock: the body
 * has already returned and the scope is waiting for exactly that retirement.
 * Waiting-for-retirement under cancellation is covered by the Daily
 * scope-exit scenario, which this example does not re-prove.
 */
func scopes(): Unit {
    let entered = Latch()
    let registration = Array<Option<RetirementRegistration>>(1, repeat: None)
    let task = spawnScoped {
        let owner = TaskScope.current().getOrThrow()
        require(owner.identity > 0, "missing scope identity")
        require(TaskScope.current().isSome(), "scope context missing inside task")
        registration[0] = Some(owner.registerRetirement({ => () }))
        entered.set()
        7
    }
    entered.wait()
    registration[0].getOrThrow().retired()
    require(task.await() == 7, "scope task result lost")
    /* A second retirement must not release anyone else's registration. */
    registration[0].getOrThrow().retired()
    require(TaskScope.current().isNone(), "scope leaked into the caller")
}

/*
 * Limiter: capacity is exact. With the only permit held, a non-blocking
 * acquisition must refuse; after return it must succeed. The blocking form is
 * exercised through the same accounting by a task that is resumed on release.
 */
func limiter(): Unit {
    let limiter = Limiter(1)
    let held = limiter.acquire()
    require(limiter.tryAcquire().isNone(), "limiter granted a permit beyond its capacity")
    require(limiter.available == 0, "held permit not accounted")

    let acquired = Latch()
    let waiter = spawn {
        let permit = limiter.acquire()
        acquired.set()
        permit.close()
    }
    held.close()
    require(acquired.awaitOpen(), "released capacity did not resume a blocked acquire")
    waiter.get()
    require(limiter.available == 1, "permits were not all returned")

    let once = limiter.acquire()
    once.close()
    once.close()
    require(limiter.available == 1, "double close returned quota twice")
    require(limiter.tryAcquire().isSome(), "free capacity was not acquirable")
}

/*
 * Channel: capacity is a hard bound. A non-blocking send must refuse at
 * capacity, and a blocked send must resume only after a receive.
 */
func channel(): Unit {
    let channel = Channel<Int64>(1)
    require(channel.trySend(1), "first value refused on an empty channel")
    require(!channel.trySend(9), "channel accepted a value beyond its capacity")
    require(channel.size == 1, "refused send still changed the queue")

    let stored = Latch()
    let sender = spawn {
        channel.send(2)
        stored.set()
    }
    require(channel.receive() == Some(1), "first value lost")
    require(stored.awaitOpen(), "blocked send did not resume after a receive")
    require(channel.receive() == Some(2), "second value lost")
    sender.get()

    channel.close()
    require(channel.isClosed, "close not visible")
    require(channel.receive() == None, "closed empty channel must end")
    require(!channel.trySend(3), "closed channel accepted a value")
    try {
        channel.send(4)
        throw IllegalStateException("send on closed channel succeeded")
    } catch (e: IllegalStateException) {
        require(e.message == "Channel is closed", "wrong closed-channel error")
    }
}

main() {
    println("[stage] cancellation")
    cancellation()
    splitCancellationPublication()
    ordinaryCancellationBeatsPreparedTicket()
    println("[stage] scopes")
    scopes()
    println("[stage] limiter")
    limiter()
    println("[stage] channel")
    channel()
    println("PASS concurrent")
}
