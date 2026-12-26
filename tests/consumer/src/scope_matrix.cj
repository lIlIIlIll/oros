package oros_consumer

import oros.bytes.ByteView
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
 * File M11 / PR13: cancelled observer B and a post-seal observer of the same read.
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
func m11SealObservers(a: FileViews, b: FileViews, p: LinuxProbe): Unit {
    let began = Latch()
    let exposed = Array<Option<Operation<Int64>>>(1, repeat: None)
    let early = Array<Option<Thread>>(3, repeat: None)
    let secondReady = Latch()
    let thirdReady = Latch()
    let fourthReady = Latch()
    let late = Array<Option<Thread>>(1, repeat: None)
    p.armPoints([LinuxProbe.BeforeDrain, LinuxProbe.AfterPublish])
    let owner = spawnScoped {
        let op = a.async.readAt(0, Array<Byte>(2, repeat: 0))
        exposed[0] = Some(op)
        early[0] = Some(Thread.currentThread)
        began.open()
        m11Observe(op, 1)
    }
    began.wait()
    let op = exposed[0].getOrThrow()
    let second = spawnScoped {
        early[1] = Some(Thread.currentThread)
        secondReady.open()
        let result = m11Observe(op, 2)
        expectIO(IOErrorKind.Cancelled, 0, { => b.direct.readAt(0, Array<Byte>(1, repeat: 0)); () })
        qualificationLogLine("[scope] m11 own-checkpoint observer=2 result=Cancelled(0)")
        result
    }
    let third = spawnScoped {
        early[2] = Some(Thread.currentThread)
        thirdReady.open()
        m11Observe(op, 3)
    }
    let fourth = try {
        require(p.waitHitAt(LinuxProbe.BeforeDrain), "M11: missing pre-seal barrier")
        secondReady.wait()
        thirdReady.wait()
        waitUntilObserving(early)
        second.requestCancel()
        waitUntilObserving(early)
        require(!op.isCompleted, "M11: observer stop completed the shared read")
        qualificationLogLine("[scope] m11 before-seal waiting=3 cancelled-observer=2")
        p.releaseStep(LinuxProbe.BeforeDrain)
        require(p.waitHitAt(LinuxProbe.AfterPublish) && !op.isCompleted, "M11: a sealed result was already observable")
        let observer = spawnScoped {
            late[0] = Some(Thread.currentThread)
            fourthReady.open()
            m11Observe(op, 4)
        }
        fourthReady.wait()
        waitUntilObserving(late)
        waitUntilObserving(early)
        require(!op.isCompleted, "M11: a post-seal observer saw the result before authority return")
        qualificationLogLine("[scope] m11 sealed-not-observable early=3 late=1")
        observer
    } finally { p.release() }
    require(owner.await() == 2 && second.await() == 2 && third.await() == 2 && fourth.await() == 2,
        "M11: observers disagree on the shared result")
    require(op.isCompleted, "M11: the result never became observable")
    require(spawnScoped { b.direct.readAt(0, Array<Byte>(1, repeat: 0)) }.await() == 1,
        "M11: observer cancellation escaped its own scope")
    qualificationLogLine("[scope] m11 all-observers-same-result early=3 late=1")
}

private func m11Observe(op: Operation<Int64>, ordinal: Int64): Int64 {
    let result = op.await()
    require(TaskScope.current().getOrThrow().isCancellationRequested == (ordinal == 2),
        "M11: cancellation did not remain local to observer B")
    require(op.isCompleted && result == 2, "M11: observer resumed without the shared result")
    qualificationLogLine("[scope] m11 observed=${ordinal} completed=true count=${result}")
    result
}

/* M36: one ordinary credit and one binding; no scope exit or retry between calls. */
func m36ImmediateReissue(file: FileViews): Unit {
    for (direct in [false, true]) {
        let facade = if (direct) { "direct" } else { "async" }
        let offset: Int64 = if (direct) { 4 } else { 0 }
        spawnScoped {
            require(file.direct.seek(SeekFrom.Begin(offset)) == offset, "M36/${facade}: read setup moved to the wrong offset")
            let firstDst = Array<Byte>(3, repeat: 0x58)
            let nextDst = Array<Byte>(3, repeat: 0x58)
            let firstRead = if (direct) { file.direct.read(firstDst) } else { file.async.read(firstDst).await() }
            let nextRead = if (direct) { file.direct.read(nextDst) } else { file.async.read(nextDst).await() }
            let prefixes = String.fromUtf8(firstDst) + "," + String.fromUtf8(nextDst)
            require(firstRead == 2 && nextRead == 2 && prefixes == (if (direct) { "efX,ghX" } else { "abX,cdX" }) &&
                file.direct.position() == offset + 4, "M36/${facade}: consecutive short reads lost the prefix, cursor, or credit")

            require(file.direct.seek(SeekFrom.Begin(offset)) == offset, "M36/${facade}: write setup moved to the wrong offset")
            let firstSrc = ByteView(if (direct) { "EF_" } else { "AB_" })
            let nextSrc = ByteView(if (direct) { "GH_" } else { "CD_" })
            let firstWrite = if (direct) { file.direct.write(firstSrc) } else { file.async.write(firstSrc).await() }
            let nextWrite = if (direct) { file.direct.write(nextSrc) } else { file.async.write(nextSrc).await() }
            require(firstWrite == 2 && nextWrite == 2 && file.direct.position() == offset + 4,
                "M36/${facade}: consecutive short writes lost progress, cursor, or credit")
            qualificationLogLine("[scope] m36 reissue facade=${facade} reads=${firstRead},${nextRead} prefixes=${prefixes} " +
                "writes=${firstWrite},${nextWrite}")
        }.await()
    }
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
