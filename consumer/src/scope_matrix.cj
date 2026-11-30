package oros_consumer

import oros.concurrent.*
import oros.io.*
import oros_linux.*

foreign {
    func oros_matrix_call_foreign(callback: CFunc<() -> Int32>): Int32
    func oros_matrix_worker_tid(): Int32
}

private let foreignFile = Array<Option<FileViews>>(1, repeat: None)

@C
func probeForeignScope(): Int32 {
    try {
        foreignFile[0].getOrThrow().direct.readAt(0, Array<Byte>(1, repeat: 0))
        0
    } catch (e: IllegalStateException) {
        if (e.message == "No registered Oros task scope") { 1 } else { 2 }
    } catch (_: Exception) {
        3
    }
}

func foreignScopeReject(a: FileViews): Unit {
    foreignFile[0] = Some(a)
    try {
        let result = spawnScoped {
            let owner = TaskScope.current().getOrThrow().identity
            let result = unsafe { oros_matrix_call_foreign(probeForeignScope) }
            require(TaskScope.current().getOrThrow().identity == owner, "foreign entry changed caller's owner")
            result
        }.await()
        require(result == 1, "foreign call did not reach host scope rejection: ${result}")
        eprintln("[scope] foreign-unscoped-rejected")
    } finally { foreignFile[0] = None }
}

func sampleScopeMigration(): Unit {
    let origin = unsafe { oros_matrix_worker_tid() }
    let logical = Thread.currentThread.id
    let owner = TaskScope.current().getOrThrow().identity
    var observed = false
    for (_ in 0..128) {
        sleep(Duration.millisecond)
        let resumed = unsafe { oros_matrix_worker_tid() }
        require(Thread.currentThread.id == logical && TaskScope.current().getOrThrow().identity == owner,
            "logical task or owner changed across cooperative suspension")
        if (resumed != origin) {
            println("[scope] migrated owner=${owner} task=${logical} from-tid=${origin} to-tid=${resumed}")
            observed = true
            break
        }
    }
    if (!observed) { println("[scope] migration-not-observed owner=${owner}") }
}

func threeObservers(a: FileViews, b: FileViews, p: LinuxProbe): Unit {
    let begun = Latch()
    let secondReady = Latch()
    let observers = Array<Option<Thread>>(3, repeat: None)
    let thirdReady = Latch()
    let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    p.arm(LinuxProbe.BeforeDrain)
    let owner = spawnScoped {
        let op = a.async.readAt(0, Array<Byte>(2, repeat: 0))
        exposed[0] = Some(op)
        observers[0] = Some(Thread.currentThread)
        begun.open()
        op.await()
    }
    begun.wait()
    p.waitHit()
    let op = exposed[0].getOrThrow()
    let second = spawnScoped {
        observers[1] = Some(Thread.currentThread)
        secondReady.open()
        let result = op.await()
        owner.await()
        expectIO(IOErrorKind.Cancelled, 0, { => b.direct.readAt(0, Array<Byte>(1, repeat: 0)); () })
        println("[scope] observer-own-checkpoint cancelled=1")
        result
    }
    let third = spawnScoped {
        observers[2] = Some(Thread.currentThread)
        thirdReady.open()
        op.await()
    }
    try {
        secondReady.wait()
        thirdReady.wait()
        waitUntilObserving(observers)
        second.requestCancel()
        waitUntilObserving(observers)
        require(!op.isCompleted, "observer cancellation settled an unrelated operation")
        println("[scope] pending-observers=3 cancelled-observers=1")
    } finally { p.release() }
    require(owner.await() == 2 && second.await() == 2 && third.await() == 2, "three observers disagree")
    require(spawnScoped { b.direct.position() }.await() == 0, "observer cancellation affected another task")
}

/*
 * SR-OBSERVERS (M11) under the R1 seal ordering.
 *
 * `AfterPublish` fires inside the seal window: `publish` has sealed the result
 * and closed the stop route, but the authority has not returned, so the
 * operation is not observable yet. Three observers were registered before the
 * seal; a fourth registers *inside* the window. All four must wait, and all
 * four must receive the same result once the authority returns.
 *
 * The old ordering made the result observable at `publish`, so the fourth
 * observer returned immediately there and `isCompleted` was already true —
 * both are asserted false here.
 */
func m11SealObservers(a: FileViews, p: LinuxProbe): Unit {
    let began = Latch()
    let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let early = Array<Option<Thread>>(3, repeat: None)
    let fourthRegistered = Latch()
    p.arm(LinuxProbe.AfterPublish)
    let owner = spawnScoped {
        let op = a.async.readAt(0, Array<Byte>(2, repeat: 0))
        exposed[0] = Some(op)
        early[0] = Some(Thread.currentThread)
        began.open()
        op.await()
    }
    began.wait()
    let op = exposed[0].getOrThrow()
    let second = spawnScoped {
        early[1] = Some(Thread.currentThread)
        op.await()
    }
    let third = spawnScoped {
        early[2] = Some(Thread.currentThread)
        op.await()
    }
    /* Park until the record is sealed and its authority has not returned. */
    p.waitHit()
    require(!op.isCompleted, "M11: a sealed result was already observable")
    let fourth = spawnScoped {
        fourthRegistered.open()
        op.await()
    }
    fourthRegistered.wait()
    /*
     * The fourth observer is registered inside the window. Give it a chance to
     * wrongly observe the sealed result before the authority returns.
     */
    sleep(Duration.millisecond * 50)
    require(!op.isCompleted, "M11: a post-seal observer saw the result before authority return")
    println("[scope] m11 sealed-not-observable early=3 late=1")
    p.release()
    require(owner.await() == 2 && second.await() == 2 && third.await() == 2 && fourth.await() == 2,
        "M11: observers disagree on the shared result")
    require(op.isCompleted, "M11: the result never became observable")
    println("[scope] m11 all-observers-same-result early=3 late=1")
}

/*
 * SR-COMPLETE-ADMIT (M36) in one task, no scope exit in between.
 *
 * Exactly one ordinary credit is available, so the successor can be admitted
 * only if the predecessor's slot and credit were returned in the same commit
 * that made its result observable. The call below is in the same task
 * immediately after `await`, so a retry loop or a fresh scope cannot hide a
 * window where the finished request still holds its resources.
 */
func m36ImmediateReissue(a: FileViews): Unit {
    /*
     * Both calls run in one task inside one scope: the second is issued on the
     * line after the first `await` returns, with no scope exit, no fresh task
     * and no retry loop in between.
     */
    let second = spawnScoped {
        let first = a.async.readAt(0, Array<Byte>(2, repeat: 0)).await()
        require(first == 2, "M36: the first request did not complete")
        a.direct.readAt(1, Array<Byte>(1, repeat: 0))
    }.await()
    require(second == 1, "M36: the successor was refused by the finished request")
    println("[scope] m36 immediate-reissue accepted=1")
}

func waitUntilObserving(observers: Array<Option<Thread>>): Unit {
    for (_ in 0..2000) {
        var pending: Int64 = 0
        for (observer in observers) {
            if (let ThreadState.Pending <- observer.getOrThrow().state) { pending++ }
        }
        if (pending == observers.size) { return }
        sleep(Duration.millisecond)
    }
    throw IllegalStateException("not all observers suspended in await")
}

func delegatedSeek(a: FileViews, p: LinuxProbe): Unit {
    let source = CancellationSource()
    let childReturned = Latch()
    let allowCacheCommit = Latch()
    let cached = Array<Int64>(1, repeat: 0)
    p.arm(LinuxProbe.BeforeDrain)
    let wrapper = spawnScoped {
        let position = a.direct.seek(SeekFrom.Begin(4), options: IOOptions(token: source.token))
        childReturned.open()
        allowCacheCommit.wait()
        cached[0] = position
        position
    }
    p.waitHit()
    try {
        source.cancel()
    } finally { p.release() }
    try {
        childReturned.wait()
        require(cached[0] == 0, "wrapper committed its cache before the child result")
    } finally { allowCacheCommit.open() }
    require(wrapper.await() == 4 && cached[0] == 4, "late stop invalidated the delegated seek")
    let next = Array<Byte>(1, repeat: 0)
    require(spawnScoped { a.direct.read(next) }.await() == 1 && next[0] == 0x34,
        "wrapper cache disagrees with the file cursor")
    println("[scope] delegated-seek-cache committed=4")
}

func timerQuiet(a: FileViews, b: FileViews, p: LinuxProbe, clock: ManualClock): Unit {
    for (claimed in [false, true]) {
        let alarm = clock.holdNextAlarm()
        let begun = Latch()
        let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
        p.arm(LinuxProbe.BeforeDrain)
        let owner = spawnScoped {
            let options = IOOptions(deadline: Some(clock.now() + Duration.second * 2))
            let op = a.async.readAt(0, Array<Byte>(2, repeat: 0), options: options)
            exposed[0] = Some(op)
            begun.open()
            op.await()
        }
        begun.wait()
        p.waitHit()
        if (claimed) {
            let fired = spawn { clock.advance() }
            try { alarm.claimed.wait() } finally { p.release() }
            try {
                alarm.cancelling.wait()
                require(!exposed[0].getOrThrow().isCompleted && !alarm.quiet.isOpen(),
                    "host published before the claimed deadline callback exited")
                spawnScoped {
                    expectIO(IOErrorKind.Busy, 0, { => b.direct.readAt(0, Array<Byte>(1, repeat: 0)); () })
                }.await()
            } finally { alarm.resume.open() }
            fired.get()
        } else {
            p.release()
        }
        require(owner.await() == 2 && alarm.quiet.isOpen(), "deadline cancellation rewrote or bypassed result")
        if (!claimed) {
            alarm.resume.open()
            clock.advance()
            require(!alarm.claimed.isOpen(), "cancelled alarm began after host publication")
        }
    }
    require(spawnScoped { b.direct.readAt(0, Array<Byte>(1, repeat: 0)) }.await() == 1,
        "timer quiescence did not restore engine credit")
    println("[clock] timer-quiet suppressed=1 waited=1")
}
