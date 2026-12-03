package quiet_probe

import oros.concurrent.{CancellationRegistration, CancellationSource}
import std.sync.{AtomicBool, AtomicInt64, SyncCounter}
import std.time.MonoTime

let entered = SyncCounter(1)
let releaseBody = SyncCounter(1)
let tailEntered = SyncCounter(1)
let releaseTail = SyncCounter(1)
let finishedTail = AtomicBool(false)
let deliveries = AtomicInt64(0)

/* Named callback so the independent Linux observer can also record its
 * actual native return, not merely this final callback-side store. */
func heldCallback(): Unit {
    deliveries.fetchAdd(1)
    entered.dec()
    releaseBody.waitUntilZero()
    tailEntered.dec()
    releaseTail.waitUntilZero()
    finishedTail.store(true)
}

class Attempt {
    private var worker: Option<Thread> = None
    private let entering = AtomicBool(false)
    private let returned = AtomicBool(false)
    private var tailAtReturn = false

    func run(registration: CancellationRegistration): Unit {
        worker = Some(Thread.currentThread)
        entering.store(true)
        registration.unsubscribe()
        tailAtReturn = finishedTail.load()
        returned.store(true)
    }

    /* There is no wait or scheduler yield in the worker between announcing
     * its identity and calling unsubscribe. A timer is only a failure bound. */
    func observe(): Bool {
        let deadline = MonoTime.now() + Duration.second * 8
        while (MonoTime.now() < deadline) {
            if (returned.load()) { return false }
            if (entering.load()) {
                if (let ThreadState.Pending <- worker.getOrThrow().state) { return true }
            }
            sleep(Duration.millisecond)
        }
        throw IllegalStateException("no Pending or return event from unsubscriber")
    }

    func sawTail(): Bool { returned.load() && tailAtReturn }
}

main(): Int64 {
    let source = CancellationSource()
    let reg = source.token.subscribe(heldCallback)
    let cancel = spawn { source.cancel() }
    entered.waitUntilZero()
    let first = Attempt()
    let a = spawn { first.run(reg) }
    let held = first.observe()
    releaseBody.dec()
    tailEntered.waitUntilZero()
    if (!held) {
        releaseTail.dec()
        a.get(); cancel.get()
        println("FAIL quiet first-unsubscribe-returned-before-Pending tail-at-return=${first.sawTail()}")
        return 11
    }
    let second = Attempt()
    let b = spawn { second.run(reg) }
    let tailHeld = second.observe()
    /* A repeated call is not allowed to return early either. If one did,
     * it sampled the tail flag before the only driver could open this gate. */
    releaseTail.dec()
    a.get(); b.get(); cancel.get()
    if (!tailHeld || !first.sawTail() || !second.sawTail()) {
        println("FAIL quiet first-Pending=${held} tail-entered=true second-Pending=${tailHeld} first-tail-at-return=${first.sawTail()} second-tail-at-return=${second.sawTail()}")
        return 12
    }
    source.cancel()
    if (deliveries.load() != 1) { throw IllegalStateException("redelivery after quiet") }
    println("PASS quiet first=Pending second=Pending callback-tail-at-each-return=true deliveries=1")
    0
}
