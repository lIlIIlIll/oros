/*
 * Real observation, stop and reap qualification for P2-04.
 *
 * Every ordering fact below comes from a real kernel event or the test gate's
 * own predicate, never from elapsed time:
 *
 *   1. `report-marker` waits for 'X' on stdin, then for 'Y', and only then
 *      exits 23. Both exit observers are stopped (`Cancelled`, then
 *      `TimedOut`) before 'X' is written. A successful 'X' write therefore
 *      proves no stopped observer closed the child's stdin or signalled it, and
 *      the child cannot have exited yet. The final `Exited(23)` proves no
 *      signal reached it and no stopped observer consumed the exit.
 *   2. The original child's exit and the original child's reap are different
 *      events. The qualification gate wraps `waitpid` only, so
 *      `waitid(WEXITED|WNOWAIT)` seals the exit and parks the reap. A late
 *      observer then gets `Exited(23)` while `isReaped` is false and the gate
 *      has consumed nothing; one release consumes that PID exactly once.
 *   3. A `waitpid` that really consumed the PID and then reported `ECHILD`
 *      keeps the sealed exit, reports `ProcessWaitError` for the reap with
 *      `isReaped == false`, fences admission and hands the same original
 *      error object to `shutdown`. The reverse window is covered too: a host
 *      that reaped the PID before this engine's `waitid` runs produces the
 *      same ownership failure with no exit at all, never a fabricated one.
 *
 * Both error windows are exercised on the public surface, and every
 * observation kind (`waitExit`, `waitReaped`, `waitResult`) has independent
 * observers whose stops do not disturb the published value.
 *
 * The capture round is the `PROC-CAPTURE` cross-row fact: the public
 * `waitResult` publishes the ordered stage exit and all three local ends after
 * they are physically released, while that original PID is still unreaped.
 * Only releasing the gate performs the genuine `waitpid`.
 *
 * Helper fixture: `consumer/native/process_observer_child.c`; the second
 * argument is a writable control file the fixture uses for its PID (it is the
 * same fixture scratch file the Daily runner already creates per scenario).
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.env.Args
import oros.io.{DirectStreamWriter, IOException, IOErrorKind, IOOptions}
import oros.path.Path
import oros.process.{ProcessCaptureLimits, ProcessCommand, ProcessExit, ProcessLaneEnd, ProcessWaitError}
import oros_linux.{LinuxProcessEngine, armProcessQualification, processObservedDescriptors, processReapCount,
    waitProcessShutdownCallers}

/*
 * `foreign` declarations are package-wide, so the gate's shared names are
 * already declared by `process_fault_signal.cj` and `ol_test_fd_is_open` by
 * `stream_e2e.cj`; declaring them again here would be an ambiguous match.
 * This scenario owns its own forwarding names instead (process_wait_gate.c).
 */
foreign {
    func ol_test_wait_gate_arm_any(): Int32
    func ol_test_wait_gate_lie_echild(): Int32
    func ol_test_wait_gate_steal_before(): Int32
    func ol_test_wait_steal_sibling(): Int32
    func ol_test_wait_sibling_reaps(): Int32
    func ol_test_observation_held(timeoutMs: Int32): Int32
    func ol_test_observation_release(): Int32
    func ol_test_observation_reaps(): Int32
    func ol_test_observation_fd_open(fd: Int32): Int32
}

private let ObserverEchild: Int32 = 10

private func observerCmd(helper: String, args: Array<String>): ProcessCommand {
    ProcessCommand(Path(helper), Args("fixture", args))
}

private func observerExit(result: ProcessExit): Int32 {
    match (result) {
        case Exited(code) => code
        case Signalled(signal) => throw IllegalStateException("the original child was signalled: ${signal}")
    }
}

private func feed(views: DirectStreamWriter, bytes: ByteView): Unit {
    let written = views.write(bytes, options: IOOptions())
    require(written == bytes.size, "a still-live original child refused its ordered stdin byte")
}

/* All three observers have passed the undecided check and installed a wake
 * before the first stop. The third remains registered for the real result. */
private func stoppedObservers(base: ManualClock, clock: ProcessTestClock, prior: Int64,
    observe: (IOOptions) -> Unit): Future<Unit> {
    var foreignRejected = false
    try { observe(IOOptions(deadline: Some(ManualClock().now()))) }
    catch (_: IllegalArgumentException) { foreignRejected = true }
    require(foreignRejected, "observer installed a deadline from a foreign clock")
    let source = CancellationSource()
    let due = Some(base.now() + Duration.second * 2)
    let before = clock.retirementFailures()
    clock.failRetirementAt(due.getOrThrow())
    let survivor = spawn {
        observe(IOOptions(deadline: Some(base.now() + Duration.minute)))
        observe(IOOptions(token: source.token)) // Late cancellation cannot rewrite a decided observation.
    }
    let cancelled = spawn {
        expectIO(IOErrorKind.Cancelled, 0, { => observe(IOOptions(token: source.token, deadline: due)) })
    }
    let expired = spawn { expectIO(IOErrorKind.TimedOut, 0, { => observe(IOOptions(deadline: due)) }) }
    clock.awaitInstalled(prior + 3)
    source.cancel()
    cancelled.get()
    base.advance()
    expired.get()
    require(clock.retirementFailures() == before + 2, "both stopped observers must retire their failing wake")
    survivor
}

/* The child cannot exit until the two markers are sent. */
private func observerStops(helper: String, control: String): Unit {
    let clock = ManualClock()
    let observed = ProcessTestClock(clock)
    let engine = LinuxProcessEngine(maxChildren: 1, clock: observed)
    require(unsafe { ol_test_wait_gate_arm_any() } == 0, "could not select the next real waitpid")
    var parked = true
    try {
        let pipeline = engine.startPipeline([observerCmd(helper, ["report-marker", control])])
        let child = pipeline.child(0)
        let exitWaiter = stoppedObservers(clock, observed, 0) { options =>
            require(observerExit(child.waitExit(options: options)) == 23, "exit waiter lost its original status")
        }
        let reapWaiter = stoppedObservers(clock, observed, 3) { options =>
            child.waitReaped(options: options)
        }
        require(!child.isReaped(), "a stopped reap observer reported a reap")
        /* Both stops are retired; the child cannot have exited because it is
         * still waiting for these bytes. A closed stdin would refuse them. */
        require(!child.isReaped() && unsafe { ol_test_observation_reaps() } == 0,
            "a stopped observer consumed the original PID")
        require(!pipeline.stdin.direct.isClosed() && !pipeline.stdout.direct.isClosed() &&
            !pipeline.stderr.direct.isClosed(), "a stopped observer closed an engine-owned end")
        spawnScoped {
            feed(pipeline.stdin.direct.writer.getOrThrow(), ByteView("X"))
            feed(pipeline.stdin.direct.writer.getOrThrow(), ByteView("Y"))
            pipeline.stdin.direct.close()
        }.await()
        require(unsafe { ol_test_observation_held(5000) } == 1,
            "waitid never sealed the exit before the parked waitpid")
        require(observerExit(child.waitExit()) == 23, "the late observer lost the real exit")
        exitWaiter.get()
        require(!child.isReaped() && unsafe { ol_test_observation_reaps() } == 0,
            "the exit observation consumed the original PID")
        require(unsafe { ol_test_observation_release() } == 0, "could not release the parked waitpid")
        parked = false
        child.waitReaped()
        reapWaiter.get()
        require(child.isReaped() && unsafe { ol_test_observation_reaps() } == 1,
            "the original PID was not consumed exactly once")
        require(observerExit(child.waitExit()) == 23, "the published exit changed after the reap")
        println("[process] observers exit,reap=Cancelled(0),TimedOut(0),survived stdin=open exited=23 pre-reap=1 " +
            "parked-reaps=0 late=Exited(23) reaps=1")
    } finally {
        if (parked) { unsafe { ol_test_observation_release(); () } }
        engine.shutdown()
    }
}

/*
 * PROC-CAPTURE cross-row: the published capture precedes the physical reap of
 * its original PID, and all three adopted local ends are already closed.
 */
private func captureReapWindow(helper: String, control: String): Unit {
    armProcessQualification()
    require(unsafe { ol_test_wait_gate_arm_any() } == 0, "could not select the next real waitpid")
    var parked = true
    let clock = ManualClock()
    let observed = ProcessTestClock(clock)
    let engine = LinuxProcessEngine(maxChildren: 1, clock: observed)
    let path = unsafe { LibC.mallocCString(control) }
    let held = try { unsafe { open(path, 0) } } finally { unsafe { LibC.free(path.getChars()) } }
    require(held >= 0, "could not open the capture release gate")
    var finished = false
    try {
        require(unsafe { flock(held, 2) } == 0, "could not hold child exit before capture observations")
        let capture = engine.capturePipeline([observerCmd(helper, ["report-gate", control, control])], ByteView.empty,
            ProcessCaptureLimits(0, 0, 0))
        let live = stoppedObservers(clock, observed, 0) { options =>
            let result = capture.waitResult(options: options)
            require(result.childCount == 1 && observerExit(result.stage(0).requireExit()) == 23,
                "a stopped sibling consumed the capture")
        }
        require(unsafe { flock(held, 8) } == 0, "could not release the original child's exit")
        live.get()
        let result = capture.waitResult()
        require(result.childCount == 1 && observerExit(result.stage(0).requireExit()) == 23,
            "the capture lost the ordered original exit")
        match (result.streams.stdinEnd) {
            case ProcessLaneEnd.Finished => ()
            case _ => throw IllegalStateException("the capture's supplied stdin did not finish")
        }
        require(result.streams.stdinBytes == 0 && result.streams.stdinFailure.isNone(),
            "the empty supplied stdin changed")
        require(unsafe { ol_test_observation_held(5000) } == 1,
            "waitid never sealed the capture's exit before the parked waitpid")
        require(unsafe { ol_test_observation_reaps() } == 0,
            "the published capture preceded the real reap")
        let ends = processObservedDescriptors()
        require(ends.size == 3, "the capture did not adopt exactly three ends")
        for (fd in ends) {
            require(fd > 2 && unsafe { ol_test_observation_fd_open(fd) } == 0,
                "a capture end was still open when the result was published")
        }
        require(processReapCount() == 0, "the published capture counted a physical reap")
        require(unsafe { ol_test_observation_release() } == 0, "could not release the parked waitpid")
        parked = false
        engine.shutdown()
        finished = true
        require(unsafe { ol_test_observation_reaps() } == 1,
            "the capture's original PID was not consumed exactly once")
        require(processReapCount() == 1, "the capture did not report exactly one real reap")
        require(capture.waitResult().childCount == 1, "a repeated waitResult lost the published capture")
        println("[process] observers capture stages=1 exit=23 stops=Cancelled(0),TimedOut(0),survived published-pre-reap=1 ends=released " +
            "parked-reaps=0 release-reaps=1 reaps=1")
    } finally {
        unsafe { close(held); () }
        if (parked) { unsafe { ol_test_observation_release(); () } }
        if (!finished) {
            try { engine.shutdown() } catch (_: Exception) { () }
        }
    }
}

/*
 * The real `waitpid` consumes the PID and then reports ECHILD. The sealed exit
 * stays readable, the reap is a reported failure (not a reap), and the same
 * error object reaches every later caller.
 */
private func reapFaultRetention(helper: String, control: String): Unit {
    require(unsafe { ol_test_wait_gate_arm_any() } == 0, "could not select the next real waitpid")
    require(unsafe { ol_test_wait_gate_lie_echild() } == 0, "could not arm the consumed-PID ECHILD report")
    var parked = true
    let engine = LinuxProcessEngine(maxChildren: 1)
    try {
        let pipeline = engine.startPipeline([observerCmd(helper, ["report-eof", control])])
        let child = pipeline.child(0)
        spawnScoped { pipeline.stdin.direct.close() }.await()
        require(unsafe { ol_test_observation_held(5000) } == 1,
            "waitid never sealed the faulted exit before the consuming waitpid")
        require(observerExit(child.waitExit()) == 23, "the sealed exit was lost before the consumption")
        require(!child.isReaped(), "the observed exit was reported as reaped")
        require(unsafe { ol_test_observation_release() } == 0, "could not release the consuming waitpid")
        parked = false
        var failure: Option<ProcessWaitError> = None
        try { child.waitReaped() } catch (error: ProcessWaitError) { failure = Some(error) }
        let original = failure.getOrThrow()
        require(original.nativeStatus == ObserverEchild, "the ownership fault lost its native status")
        require(!child.isReaped(), "a failed reap was reported as a reap")
        require(observerExit(child.waitExit()) == 23, "a wait failure rewrote the sealed exit")
        require(unsafe { ol_test_observation_reaps() } == 1, "the PID was not genuinely consumed once")
        var faulted = false
        try {
            engine.shutdown()
            ()
        } catch (error: ProcessWaitError) {
            require(refEq(original, error), "shutdown replaced the original wait failure")
            faulted = true
        }
        require(faulted, "shutdown reported success over an ownership failure")
        expectIO(IOErrorKind.Closed, 0, { => engine.startPipeline([observerCmd(helper, ["report-eof", control])]) })
        println("[process] observers fault exit=23 reap-error=ECHILD reaped=false same-object=true " +
            "next=Closed(0) consumed=1")
    } finally {
        if (parked) { unsafe { ol_test_observation_release(); () } }
        try { engine.shutdown() } catch (_: Exception) { () }
        catch (_: Error) { () }
    }
}

/*
 * The owner reaps the PID before the engine's waitid ever runs, so no exit is
 * sealed: both public observations can only deliver the ownership failure, and
 * it is the same object the engine latches for admission and shutdown.
 */
private func reapFaultBeforeExit(helper: String, control: String): Unit {
    require(unsafe { ol_test_wait_gate_arm_any() } == 0, "could not select the next real waitid")
    require(unsafe { ol_test_wait_gate_steal_before() } == 0, "could not arm the pre-exit ownership theft")
    var parked = true
    let base = ManualClock()
    let clock = ProcessTestClock(base)
    let engine = LinuxProcessEngine(maxChildren: 1, clock: clock)
    try {
        let pipeline = engine.startPipeline([observerCmd(helper, ["report-eof", control])])
        let child = pipeline.child(0)
        let due = base.now() + Duration.minute
        clock.failRetirementAt(due)
        let opts = IOOptions(deadline: Some(due))
        let exitWait = spawn { originalWaitFailure({ => child.waitExit(options: opts); () }) }
        let reapWait = spawn { originalWaitFailure({ => child.waitReaped(options: opts) }) }
        clock.awaitInstalled(2)
        spawnScoped { pipeline.stdin.direct.close() }.await()
        let original = exitWait.get()
        require(original.nativeStatus == ObserverEchild && refEq(original, reapWait.get()) &&
            clock.retirementFailures() == 2, "a secondary cleanup error replaced an original PID ownership failure")
        require(!child.isReaped(), "a stolen exit was reported as reaped")
        require(unsafe { ol_test_observation_reaps() } == 1, "the steal consumed the PID exactly once")
        parked = false
        var faulted = false
        try {
            engine.shutdown()
            ()
        } catch (error: ProcessWaitError) {
            require(refEq(original, error), "shutdown replaced the pre-exit fault")
            faulted = true
        }
        require(faulted, "shutdown reported success without a sealed exit")
        expectIO(IOErrorKind.Closed, 0, { => engine.startPipeline([observerCmd(helper, ["report-eof", control])]) })
        println("[process] observers fault-before exit=none reap-error=ECHILD same-object=true next=Closed(0)")
    } finally {
        if (parked) { unsafe { ol_test_observation_release(); () } }
        try { engine.shutdown() } catch (_: Exception) { () }
        catch (_: Error) { () }
    }
}

private func originalWaitFailure(body: () -> Unit): ProcessWaitError {
    try { body() } catch (failure: ProcessWaitError) { return failure }
    throw IllegalStateException("expected the original PID ownership failure")
}

func processWaitFence(helper: String, control: String): Unit {
    let engine = LinuxProcessEngine(maxChildren: 2)
    armProcessQualification()
    let cmd = observerCmd(helper, ["report-eof", control])
    try {
        require(unsafe { ol_test_wait_gate_arm_any() } == 0, "could not select the healthy PID")
        let healthy = engine.startPipeline([cmd])
        spawnScoped { healthy.stdin.direct.close() }.await()
        let kept = healthy.child(0)
        require(observerExit(kept.waitExit()) == 23 && unsafe { ol_test_observation_held(5000) } == 1,
            "healthy PID must be between exit and waitpid")
        require(unsafe { ol_test_wait_steal_sibling() } == 1, "healthy waitpid gate is not held")
        let sibling = engine.startPipeline([cmd])
        let lost = sibling.child(0)
        spawnScoped { sibling.stdin.direct.close() }.await()
        let original = originalWaitFailure({ => lost.waitExit(); () })
        require(original.nativeStatus == ObserverEchild && !lost.isReaped() &&
            refEq(original, originalWaitFailure({ => lost.waitReaped() })) &&
            unsafe { ol_test_wait_sibling_reaps() } == 1, "lost PID exit or ownership was invented")
        expectIO(IOErrorKind.Closed, 0, { => engine.startPipeline([cmd]); () })
        let a = spawn { originalWaitFailure({ => engine.shutdown() }) }
        let b = spawn { originalWaitFailure({ => engine.shutdown() }) }
        require(waitProcessShutdownCallers(2) && a.tryGet().isNone() && b.tryGet().isNone() &&
            !kept.isReaped() && unsafe { ol_test_observation_reaps() } == 0,
            "ownership fault bypassed the other PID's real waitpid")
        unsafe { ol_test_observation_release(); () }
        kept.waitReaped()
        require(refEq(original, a.get()) && refEq(original, b.get()) &&
            refEq(original, originalWaitFailure({ => engine.shutdown() })) && kept.isReaped() &&
            observerExit(kept.waitExit()) == 23 && processReapCount() == 1 &&
            unsafe { ol_test_observation_reaps() } == 1, "join must retain one healthy reap and original ECHILD")
        println("[process] ownership-fence lost=ECHILD stolen=1 healthy=23 held-reaps=0 callers=2 returned=0 released-reaps=1 repeated=same")
    } finally {
        unsafe { ol_test_observation_release(); () }
        try { engine.shutdown() } catch (_: ProcessWaitError) { () }
    }
}

func processObservers(helper: String, control: String): Unit {
    observerStops(helper, control)
    captureReapWindow(helper, control)
    reapFaultRetention(helper, control)
    reapFaultBeforeExit(helper, control)
}
