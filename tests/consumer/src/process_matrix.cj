package oros_consumer

import oros.bytes.{ByteView, compare}
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.env.{Args, Environment}
import oros.io.{DirectReader, EngineLimits, IOException, IOErrorKind, IOOptions}
import oros.path.Path
import oros.process.{ProcessCaptureLimits, ProcessCommand, ProcessExit, ProcessLaneEnd, ProcessLaunchError,
    ProcessOutput, ProcessReleaseFailure}
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.{LinuxProcessEngine, armProcessQualification, breakProcessStreamCompletionForQualification,
    armProcessCaptureExitHold, armProcessIOCapacity, armProcessReferenceReturnHold,
    failNextProcessChildrenAllocation, finishProcessQualification, processCaptureTaskExitCount,
    processReapCount, processRollbackLedger, resumeProcessCaptureExit, resumeProcessReferenceReturn,
    waitProcessAdmissionFenced, waitProcessCaptureExitHeld, waitProcessCaptureTaskExits, waitProcessReaps,
    waitProcessReferenceReturnHeld, waitProcessShutdownCallers}
import std.sync.Monitor

foreign {
    func open(path: CString, flags: Int32): Int32
    func flock(fd: Int32, op: Int32): Int32
}

private func childCommand(helper: String, args: Array<String>): ProcessCommand {
    ProcessCommand(Path(helper), Args("fixture", args))
}

private func exitCode(result: ProcessExit): Int32 {
    match (result) {
        case Exited(code) => code
        case Signalled(signal) => throw IllegalStateException("Unexpected signal ${signal}")
    }
}

private func verifyOutput(out: ProcessOutput, prefix: ByteView, count: Int64, overflow: Bool): Unit {
    require(compare(out.prefix, prefix) == EQ && out.observedBytes == count && out.overflow == overflow && out.failure.isNone(),
        "wrong process prefix, count, overflow or error")
}

private func literalProcess(helper: String): Unit {
    let engine = LinuxProcessEngine(maxChildren: 3)
    try {
        let literal = ProcessCommand(Path(helper), Args("literal argv zero", ["literal", "a; $OROS_PROCESS_LITERAL", ""]),
            environment: Environment.empty().extended("OROS_PROCESS_LITERAL", "v = literal"))
        let captured = engine.capturePipeline([literal], ByteView.empty, ProcessCaptureLimits(3, 3, 6)).waitResult()
        require(captured.childCount == 1 && exitCode(captured.stage(0).requireExit()) == 37, "lost actual nonzero exit")
        require(captured.streams.stdinBytes == 0 && captured.streams.stdinFailure.isNone(), "not empty stdin")
        verifyOutput(captured.streams.stdout, ByteView("abc"), 3, false)
        verifyOutput(captured.streams.stderr, ByteView("DEF"), 4, true)
        let zero = engine.capturePipeline([literal], ByteView.empty, ProcessCaptureLimits(0, 0, 0)).waitResult()
        require(exitCode(zero.stage(0).requireExit()) == 37, "discard changed exit")
        verifyOutput(zero.streams.stdout, ByteView.empty, 3, true)
        verifyOutput(zero.streams.stderr, ByteView.empty, 4, true)
        let empty = engine.capturePipeline([childCommand(helper, ["wait-eof"])], ByteView.empty,
            ProcessCaptureLimits(0, 0, 0)).waitResult()
        require(exitCode(empty.stage(0).requireExit()) == 23, "stdin was not closed after empty input")
        verifyOutput(empty.streams.stdout, ByteView.empty, 0, false)
        verifyOutput(empty.streams.stderr, ByteView.empty, 0, false)
        println("[process] literal argv=verified env=explicit exact=3 plus-one=4 zero-caps=verified empty=0 exit=37")
    } finally { engine.shutdown() }
}

private class ProcessFailingWake <: WakeToken {
    ProcessFailingWake(let alarm: WakeToken, let onRetire: () -> Unit) {}
    public func cancelWake(): Unit {
        alarm.cancelWake()
        onRetire()
        throw IllegalStateException("observer deadline cleanup failed after retirement")
    }
}

class ProcessTestClock <: Clock {
    private let base: ManualClock
    private let gate = Monitor()
    private var installed: Int64 = 0
    private var badDeadline: Option<MonotonicInstant> = None
    private var failures: Int64 = 0

    func failRetirementAt(at: MonotonicInstant): Unit { synchronized(gate) { badDeadline = Some(at) } }
    func retirementFailures(): Int64 { synchronized(gate) { failures } }

    init(base: ManualClock) { this.base = base }
    public func now(): MonotonicInstant { base.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        let alarm = base.scheduleWake(at, onDue)
        let fail = synchronized(gate) {
            installed++
            gate.notifyAll()
            match (badDeadline) {
                case Some(due) => at - due <= Duration.Zero && due - at <= Duration.Zero
                case None => false
            }
        }
        if (fail) { ProcessFailingWake(alarm, { => synchronized(gate) { failures++; () } }) }
        else { alarm }
    }

    func awaitInstalled(count: Int64): Unit {
        synchronized(gate) {
            while (installed < count) {
                require(gate.wait(timeout: Duration.second * 5), "observer did not install its wake")
            }
        }
    }
}

private func processBackpressure(helper: String, gatePath: String, clock: ManualClock): Unit {
    let path = unsafe { LibC.mallocCString(gatePath) }
    let held = try { unsafe { open(path, 0) } } finally { unsafe { LibC.free(path.getChars()) } }
    require(held >= 0, "could not open capture fixture gate")
    require(unsafe { flock(held, 2) } == 0, "could not hold capture fixture gate")
    let observerClock = ProcessTestClock(clock)
    let engine = LinuxProcessEngine(maxChildren: 2, maxCaptureBytes: 139277, clock: observerClock)
    var released = false
    try {
        let input = Array<Byte>(131072, repeat: 0x49)
        let capture = engine.capturePipeline([childCommand(helper, ["flood", gatePath]), childCommand(helper, ["relay"])],
            ByteView(input), ProcessCaptureLimits(5, 8, 13))
        // Constructor must have snapshotted; only the fixture gate releases the child.
        input[0] = 0x58
        let cancelled = CancellationSource()
        let due = Some(clock.now() + Duration.second * 2)
        let cancelledObserver = spawn {
            expectIO(IOErrorKind.Cancelled, 0, { => capture.waitResult(options: IOOptions(token: cancelled.token, deadline: due)) })
        }
        observerClock.awaitInstalled(1)
        cancelled.cancel()
        cancelledObserver.get()
        let timedObserver = spawn {
            expectIO(IOErrorKind.TimedOut, 0, { => capture.waitResult(options: IOOptions(deadline: due)) })
        }
        observerClock.awaitInstalled(2)
        clock.advance()
        timedObserver.get()
        println("[process] held-child observations=Cancelled,TimedOut")
        require(unsafe { flock(held, 8) } == 0, "could not release capture fixture gate")
        released = true
        let result = capture.waitResult()
        require(result.childCount == 2 && exitCode(result.stage(0).requireExit()) == 34 &&
            exitCode(result.stage(1).requireExit()) == 0,
            "pipeline changed exit or did not read the verified input")
        require(result.streams.stdinBytes == 131072 && result.streams.stdinFailure.isNone(), "wrong supplied stdin count")
        verifyOutput(result.streams.stdout, ByteView("OOOOO"), 131072, true)
        verifyOutput(result.streams.stderr, ByteView("EEEEEEEE"), 131072, true)
        println("[process] concurrent-pipes stdin=${result.streams.stdinBytes} stdout=${result.streams.stdout.observedBytes} " +
            "stderr=${result.streams.stderr.observedBytes} exit=34,0")
    } finally {
        if (!released) { unsafe { flock(held, 8) } }
        unsafe { close(held) }
        engine.shutdown()
    }
}

private func fill(reader: DirectReader, expected: ByteView): Unit {
    var count: Int64 = 0
    while (count != expected.size) {
        let chunk = Array<Byte>(expected.size - count, repeat: 0x58)
        let n = reader.read(chunk, options: IOOptions())
        require(n > 0, "read ended before the fixture sent its exact prefix")
        require(compare(ByteView(chunk).slice(0, n), expected.slice(count, n)) == EQ, "fixture returned a different prefix")
        count += n
    }
}

private func processLateEOF(helper: String): Unit {
    let engine = LinuxProcessEngine(maxChildren: 2)
    try {
        let pipeline = engine.startPipeline([childCommand(helper, ["late-eof"])])
        let child = pipeline.child(0)
        require(exitCode(child.waitExit()) == 17, "expected the original exit, not the inherited writer")
        child.waitReaped()
        require(child.isReaped(), "original wait was not reaped")
        println("[process] original-exit=17 originally-reaped=true")
        spawnScoped {
            let stdout = pipeline.stdout.direct.reader.getOrThrow()
            fill(stdout, ByteView("pre"))
            require(pipeline.stdin.direct.writer.getOrThrow().write(ByteView("!"), options: IOOptions()) == 1,
                "release not written")
            pipeline.stdin.direct.close()
            fill(stdout, ByteView("post"))
            require(stdout.read(Array<Byte>(1, repeat: 0x58), options: IOOptions()) == 0, "real pipe EOF missing")
            pipeline.closeStreams()
        }.await()
        println("[process] inherited-writer prefix=pre,post eof=0")
        let signalled = engine.capturePipeline([childCommand(helper, ["signal"])], ByteView.empty,
            ProcessCaptureLimits(0, 0, 0)).waitResult()
        match (signalled.stage(0).requireExit()) {
            case Signalled(signal) => require(signal == 15, "wrong original signal")
            case Exited(_) => throw IllegalStateException("signal was rewritten as exit code")
        }
        println("[process] original-signal=15")
    } finally { engine.shutdown() }
}

private func processAdmission(helper: String): Unit {
    let engine = LinuxProcessEngine(maxChildren: 2, maxLaunchBytes: 8192)
    let wait = childCommand(helper, ["wait-eof"])
    let relay = childCommand(helper, ["relay"])
    try {
        let held = engine.startPipeline([wait])
        expectIO(IOErrorKind.Busy, 0, { => engine.startPipeline([relay, relay]) })
        expectIO(IOErrorKind.Cancelled, 0, { =>
            let stale = CancellationSource()
            stale.cancel()
            held.child(0).waitExit(options: IOOptions(token: stale.token))
        })
        spawnScoped({ => held.closeStreams() }).await()
        held.child(0).waitReaped()
        require(exitCode(held.child(0).waitExit()) == 23, "observer cancellation changed the child")
        var launchFailed = false
        try { engine.startPipeline([wait, childCommand("/proc/self/fd/oros-process-no-such", ["relay"])]) }
        catch (error: ProcessLaunchError) {
            require(error.stage == 1 && error.nativeStatus == 2, "partial launch lost stage or ENOENT")
            launchFailed = true
        }
        require(launchFailed, "partial launch exposed a pipeline")
        println("[process] full-plan refusal=Busy partial-launch=stage1,ENOENT retained-child-exit=23")
    } finally { engine.shutdown() }
    let shutdownEngine = LinuxProcessEngine(maxChildren: 1)
    let closed = shutdownEngine.startPipeline([wait])
    spawnScoped {
        closed.stdin.direct.close()
        closed.stdout.direct.close()
        closed.stderr.direct.close()
    }.await()
    closed.child(0).waitReaped()
    require(exitCode(closed.child(0).waitExit()) == 23, "individual close did not send EOF")
    let live = shutdownEngine.startPipeline([wait])
    println("[process] individual close ended=3 reaped=1 slot-reused=1")
    shutdownEngine.shutdown()
    require(live.stdin.direct.isClosed() && live.stdout.direct.isClosed() && live.stderr.direct.isClosed(),
        "shutdown returned with live parent pipe ends")
    require(live.child(0).isReaped() && exitCode(live.child(0).waitExit()) == 23,
        "shutdown did not deliver stdin EOF and reap the same child")
    expectIO(IOErrorKind.Closed, 0, { => shutdownEngine.startPipeline([wait]) })
    shutdownEngine.shutdown()
    println("[process] shutdown EOF-exit=23 originals-reaped=true handles=closed next=Closed")
}

private func processAttachRollback(helper: String): Unit {
    let engine = LinuxProcessEngine(maxChildren: 1)
    let original = IllegalStateException("forced stdout attachment failure")
    armProcessQualification(failure: Some(original))
    var observed = false
    try {
        try { engine.startPipeline([childCommand(helper, ["wait-eof"])]) }
        catch (error: Exception) {
            require(refEq(original, error), "rollback replaced the initiating failure")
            observed = true
        }
        require(observed, "partial attachment exposed a pipeline")
    } finally { engine.shutdown() }
    let (fd, reaps) = finishProcessQualification()
    for (i in 0..fd.size) {
        require(fd[i] > 2 && unsafe { ol_test_fd_is_open(fd[i]) } == 0, "rollback leaked a parent's endpoint")
        for (j in 0..i) { require(fd[i] != fd[j], "rollback observed aliased parent endpoints") }
    }
    require(reaps == 1, "rolled-back pipeline did not reap its original child")
    println("[process] attach rollback original=true stdin=${fd[0]} stdout=${fd[1]} stderr=${fd[2]} closed=3 reaps=${reaps}")
}

private func processCaptureFault(helper: String): Unit {
    let engine = LinuxProcessEngine(maxChildren: 1)
    /*
     * Only this scenario arms the terminal read and separate release faults;
     * the read fault fires on the same request that really consumed "abc", and
     * stderr is deliberately one byte short so overflow is provable.
     */
    armProcessQualification(streamFault: true)
    try {
        let literal = ProcessCommand(Path(helper), Args("literal argv zero", ["literal", "a; $OROS_PROCESS_LITERAL", ""]),
            environment: Environment.empty().extended("OROS_PROCESS_LITERAL", "v = literal"))
        let result = engine.capturePipeline([literal], ByteView.empty, ProcessCaptureLimits(8, 3, 11)).waitResult()
        let out = result.streams.stdout
        let error = out.failure.getOrThrow()
        match (out.end) {
            case ProcessLaneEnd.IoFailure => ()
            case _ => throw IllegalStateException("A terminal read error must end the output lane as IoFailure")
        }
        /* The prefix was written once by the child and consumed by that one read. */
        require(compare(out.prefix, ByteView("abc")) == EQ && out.observedBytes == 3 && !out.overflow,
            "stdout fault lost the settled prefix or invented bytes")
        require(error.kind == IOErrorKind.Other && error.nativeStatus == 5 && error.transferred == 3,
            "terminal read lost native EIO or the real request progress")
        let release = out.releaseFailure.getOrThrow()
        match (release) {
            case ProcessReleaseFailure.IoFailure(failed) =>
                require(failed.nativeStatus == 5 && failed.transferred == 0,
                    "separate release must keep native EIO with no request progress")
            case _ => throw IllegalStateException("A release fault must stay a reporting failure, not a lane end")
        }
        require(exitCode(result.stage(0).requireExit()) == 37, "read failure replaced the original process exit")
        let sibling = result.streams.stderr
        match (sibling.end) {
            case ProcessLaneEnd.Finished => ()
            case _ => throw IllegalStateException("an overflowing sibling lane must finish, not fail or stop")
        }
        require(compare(sibling.prefix, ByteView("DEF")) == EQ && sibling.observedBytes == 4 && sibling.overflow &&
            sibling.failure.isNone(), "sibling lane did not overflow its own cap independently")
        println("[process] capture read-prefix=3 terminal=5,3 release=5,0 sibling=4 overflow=true exit=37")
    } finally { engine.shutdown() }
    let (fd, reaps) = finishProcessQualification()
    require(fd[1] > 2 && unsafe { ol_test_fd_is_open(fd[1]) } == 0 && reaps == 1, "fault owner did not retire")
    println("[process] capture failure-fd=${fd[1]} closed=true reaps=${reaps}")
}

/*
 * Byte budgets are independent of session and PID credits, and of each other.
 *
 * Rejections come first, each before any pipe2 or posix_spawn: input over the
 * per-engine maximum, the aggregate one byte over what the remaining scratch
 * leaves, and a per-call output budget that exceeds the caller's own total.
 * Then two real captures each charge 16396/2 = 8198, and the third capture is
 * Busy while PIDs and sessions are still free. After both real captures
 * retire, the same charge is admitted again.
 */
private func processCaptureBudget(helper: String, gatePath: String): Unit {
    let path = unsafe { LibC.mallocCString(gatePath) }
    let held = try { unsafe { open(path, 0) } } finally { unsafe { LibC.free(path.getChars()) } }
    require(held >= 0, "could not open budget fixture gate")
    require(unsafe { flock(held, 2) } == 0, "could not hold budget fixture gate")
    /*
     * 1 input + 3 stdout + 2 stderr + 2 x 4096 scratch = 8198 per capture.
     * Two captures exactly fill 16396, so a third has nothing left even though
     * a PID and a session still remain available.
     */
    let engine = LinuxProcessEngine(maxChildren: 3, maxSessions: Some(3), maxInputBytes: 1, maxCaptureBytes: 16396)
    var released = false
    armProcessQualification()
    try {
        let relay = childCommand(helper, ["relay"])
        let pipes = unsafe { ol_test_proc_pipe_calls() }
        let spawns = unsafe { ol_test_proc_spawn_calls() }
        let unmutated = Array<Byte>(2, repeat: 0x49)
        var belowFloor = false
        try { LinuxProcessEngine(maxChildren: 1, maxCaptureBytes: 8191).shutdown() }
        catch (_: IllegalArgumentException) { belowFloor = true }
        require(belowFloor, "accepted a capture budget one byte below the two scratch buffers")
        expectIO(IOErrorKind.LimitExceeded, 0, { =>
            engine.capturePipeline([relay], ByteView(unmutated), ProcessCaptureLimits(3, 2, 5))
        })
        require(unmutated.size == 2 && unmutated[0] == 0x49 && unmutated[1] == 0x49,
            "a rejected input was mutated before the budget decision")
        /* Remaining after both scratch buffers is 16396 - 8192 = 8204. */
        expectIO(IOErrorKind.LimitExceeded, 0, { =>
            engine.capturePipeline([relay], ByteView.empty, ProcessCaptureLimits(8196, 9, 8205))
        })
        var perCall = false
        try {
            ProcessCaptureLimits(9, 1, 9)
            ()
        } catch (error: IOException) {
            require(error.kind == IOErrorKind.LimitExceeded && error.transferred == 0,
                "the per-call budget rejection lost its own status or progress")
            perCall = true
        }
        require(perCall, "an output budget beyond the caller's total was accepted")
        var invalid = 0
        try {
            ProcessCaptureLimits(-1, 0, 0)
            ()
        } catch (_: IllegalArgumentException) { invalid++ }
        try {
            ProcessCaptureLimits(0, -1, 0)
            ()
        } catch (_: IllegalArgumentException) { invalid++ }
        try {
            ProcessCaptureLimits(0, 0, -1)
            ()
        } catch (_: IllegalArgumentException) { invalid++ }
        require(invalid == 3, "a negative capture byte limit was not an argument error")
        require(unsafe { ol_test_proc_pipe_calls() } == pipes && unsafe { ol_test_proc_spawn_calls() } == spawns,
            "a rejected byte budget reached pipe2 or posix_spawn")
        /*
         * At exactly the floor (two scratch buffers) one empty capture fits, and
         * a second is refused only while the first still holds its lease: the
         * published result is not a reclaimed session.
         */
        let floorEngine = LinuxProcessEngine(maxChildren: 2, maxCaptureBytes: 8192)
        try {
            armProcessCaptureExitHold()
            let first = floorEngine.capturePipeline([relay], ByteView.empty, ProcessCaptureLimits(0, 0, 0))
            let held = first.waitResult()
            require(exitCode(held.stage(0).requireExit()) == 0, "the charge floor did not admit an empty capture")
            require(waitProcessCaptureExitHeld(), "the floor capture never reached its exit barrier")
            let floorSpawns = (unsafe { ol_test_proc_pipe_calls() }, unsafe { ol_test_proc_spawn_calls() })
            expectIO(IOErrorKind.Busy, 0, { =>
                floorEngine.capturePipeline([relay], ByteView.empty, ProcessCaptureLimits(0, 0, 0))
            })
            require((unsafe { ol_test_proc_pipe_calls() }, unsafe { ol_test_proc_spawn_calls() }) == floorSpawns,
                "a Busy floor admission still reached pipe2 or posix_spawn")
            resumeProcessCaptureExit()
            require(waitProcessCaptureTaskExits(1), "the floor capture did not retire after release")
            require(exitCode(floorEngine.capturePipeline([relay], ByteView.empty,
                ProcessCaptureLimits(0, 0, 0)).waitResult().stage(0).requireExit()) == 0,
                "the floor charge was not returned after the coordinator exited")
        } finally { resumeProcessCaptureExit(); floorEngine.shutdown() }
        /*
         * The child blocks on the gate before reading or writing, so both
         * admissions are genuinely in flight when the third is refused.
         */
        let budget = childCommand(helper, ["budget", gatePath])
        let priorExits = processCaptureTaskExitCount()
        let source = [0x49u8]
        let first = engine.capturePipeline([budget], ByteView(source), ProcessCaptureLimits(3, 2, 5))
        let second = engine.capturePipeline([budget], ByteView(source), ProcessCaptureLimits(3, 2, 1048576))
        /* Eligibility is decided and the input already snapshotted here. */
        source[0] = 0x58
        let afterTwo = (unsafe { ol_test_proc_pipe_calls() }, unsafe { ol_test_proc_spawn_calls() })
        require(afterTwo[0] > pipes && afterTwo[1] > spawns, "the held captures did not really launch")
        expectIO(IOErrorKind.Busy, 0, { =>
            engine.capturePipeline([relay], ByteView.empty, ProcessCaptureLimits(3, 2, 5))
        })
        require((unsafe { ol_test_proc_pipe_calls() }, unsafe { ol_test_proc_spawn_calls() }) == afterTwo,
            "the busy admission still reached pipe2 or posix_spawn")
        require(unsafe { flock(held, 8) } == 0, "could not release budget fixture gate")
        released = true
        for (owner in [first, second]) {
            let result = owner.waitResult()
            require(result.childCount == 1 && exitCode(result.stage(0).requireExit()) == 46,
                "a budget capture lost its real exit")
            /* The child verified its own first byte, so exit 46 proves the
             * snapshot, not the caller's later mutation. */
            require(result.streams.stdinBytes == 1 && result.streams.stdinFailure.isNone(),
                "a budget capture did not accept exactly one input byte")
            verifyOutput(result.streams.stdout, ByteView("abc"), 3, false)
            verifyOutput(result.streams.stderr, ByteView("DE"), 2, false)
        }
        require(waitProcessCaptureTaskExits(priorExits + 2), "the two charged captures did not retire")
        let third = engine.capturePipeline([budget], ByteView([0x49u8]), ProcessCaptureLimits(3, 2, 5)).waitResult()
        require(exitCode(third.stage(0).requireExit()) == 46, "a reclaimed session did not admit the next capture")
        verifyOutput(first.waitResult().streams.stdout, ByteView("abc"), 3, false)
        println("[process] budget charge=8198 sessions=2 third=Busy reclaimed=reused " +
            "input=LimitExceeded aggregate=LimitExceeded percall=LimitExceeded invalid=${invalid} " +
            "below-floor=refused floor=8192 wide-total=1048576 retained=3,2 zero-spawn=true")
    } finally {
        if (!released) { unsafe { flock(held, 8) } }
        unsafe { close(held) }
        engine.shutdown()
    }
}

/*
 * A capture whose direct child has already exited and been reaped, while an
 * inherited grandchild still holds stdout open.
 *
 * Ordering matters: the direct reap is awaited BEFORE any shutdown, so the
 * child cannot be raced into SIGPIPE and the retained prefix is real. Shutdown
 * then withdraws the live capture as `EngineStopped` rather than inventing an
 * EOF, and it is an ordinary stop, so both callers return normally.
 *
 * Two independent shutdown callers are separately parked: first at the
 * published-result barrier, then at the reference barrier. Their return latches
 * prove neither had returned while parked.
 */
private func independentCaptureShutdown(helper: String, gatePath: String): Unit {
    let clock = SystemClock()
    let engine = LinuxProcessEngine(maxChildren: 2, clock: clock)
    armProcessQualification()
    let path = unsafe { LibC.mallocCString(gatePath) }
    let held = try { unsafe { open(path, 0) } } finally { unsafe { LibC.free(path.getChars()) } }
    require(held >= 0, "could not open capture ordering gate")
    try {
        require(unsafe { flock(held, 2) } == 0, "could not hold first child")
        let first = engine.capturePipeline([childCommand(helper, ["held-eof", gatePath])],
            ByteView.empty, ProcessCaptureLimits(0, 0, 0))
        let second = engine.capturePipeline([childCommand(helper, ["held-stdout", gatePath])],
            ByteView.empty, ProcessCaptureLimits(3, 0, 3))
        require(waitProcessReaps(1), "second capture did not reap its original child")
        let doneA = Latch()
        let doneB = Latch()
        let a = spawn { try { engine.shutdown() } finally { doneA.open() } }
        let b = spawn { try { engine.shutdown() } finally { doneB.open() } }
        require(waitProcessShutdownCallers(2), "two shutdown callers did not enter")
        let result = second.waitResult(options: IOOptions(deadline: Some(clock.now() + Duration.second * 3)))
        require(exitCode(result.stage(0).requireExit()) == 17 &&
            compare(result.streams.stdout.prefix, ByteView("pre")) == EQ &&
            result.streams.stdout.end == ProcessLaneEnd.EngineStopped, "second capture lost its own stop or exit")
        require(processReapCount() == 1 && !doneA.isOpen() && !doneB.isOpen(),
            "publishing a sibling result bypassed the first child")
        require(unsafe { flock(held, 8) } == 0, "could not release first child")
        a.get()
        b.get()
        require(exitCode(first.waitResult().stage(0).requireExit()) == 23 && processReapCount() == 2,
            "first capture did not finish with its own exit")
        println("[process] independent-captures first=held second=17,pre,EngineStopped " +
            "parked-callers=2 reaps-before=1 first-exit=23 reaps-after=2")
    } finally {
        unsafe { close(held); () }
        engine.shutdown()
    }
}

private func processInheritedShutdown(helper: String, gatePath: String): Unit {
    independentCaptureShutdown(helper, gatePath)
    let engine = LinuxProcessEngine(maxChildren: 1, maxCaptureBytes: 16396)
    armProcessQualification()
    let path = unsafe { LibC.mallocCString(gatePath) }
    let held = try { unsafe { open(path, 0) } } finally { unsafe { LibC.free(path.getChars()) } }
    require(held >= 0, "could not open inherited fixture gate")
    require(unsafe { flock(held, 2) } == 0, "could not hold inherited fixture gate")
    try {
        armProcessCaptureExitHold()
        armProcessReferenceReturnHold()
        let owner = engine.capturePipeline([childCommand(helper, ["held-stdout", gatePath])],
            ByteView.empty, ProcessCaptureLimits(3, 0, 3))
        /* The child wrote everything and forked its holder before this returns. */
        require(waitProcessReaps(1), "the direct child was never really reaped")
        let exitedFirst = Latch()
        let first = spawn {
            try {
                engine.shutdown()
                Option<Exception>.None
            } catch (error: Exception) {
                Some(error)
            } finally {
                exitedFirst.open()
            }
        }
        require(waitProcessShutdownCallers(1), "the first shutdown caller never entered")
        require(waitProcessCaptureExitHeld(), "the capture never reached the published-result barrier")
        require(!exitedFirst.isOpen(), "the first shutdown caller returned while parked")
        let result = owner.waitResult()
        require(exitCode(result.stage(0).requireExit()) == 17, "the direct child exit was rewritten")
        let joinedBefore = processCaptureTaskExitCount()
        require(joinedBefore == 0, "the task join was reported before the first barrier was resumed")
        let exitedSecond = Latch()
        let second = spawn {
            try {
                engine.shutdown()
                Option<Exception>.None
            } catch (error: Exception) {
                Some(error)
            } finally {
                exitedSecond.open()
            }
        }
        require(waitProcessShutdownCallers(2), "the second shutdown caller never entered")
        require(!exitedSecond.isOpen(), "the second shutdown caller returned while parked")
        resumeProcessCaptureExit()
        require(waitProcessReferenceReturnHeld(), "the supervisor never reached the reference barrier")
        require(processCaptureTaskExitCount() > joinedBefore,
            "the real task join was not observed between the two barriers")
        require(!exitedFirst.isOpen() && !exitedSecond.isOpen(),
            "a shutdown caller returned before the supervisor released its reference")
        resumeProcessReferenceReturn()
        /* An explicit stop is normal: no caller reports a fault. */
        require(first.get().isNone(), "a normal shutdown reported a fault")
        require(second.get().isNone(), "a repeated normal shutdown reported a different result")
        let retained = owner.waitResult()
        require(exitCode(retained.stage(0).requireExit()) == 17 &&
            retained.streams.stdout.observedBytes == result.streams.stdout.observedBytes &&
            compare(retained.streams.stdout.prefix, ByteView("pre")) == EQ,
            "shutdown invalidated the published capture")
        match (result.streams.stdout.end) {
            case ProcessLaneEnd.EngineStopped => ()
            case _ => throw IllegalStateException("a stopped capture invented a stdout EOF")
        }
        require(compare(result.streams.stdout.prefix, ByteView("pre")) == EQ,
            "the settled stdout prefix was not the retained head")
        require(result.streams.stdout.observedBytes >= 3, "fewer than the retained bytes were observed")
        /* stderr may legitimately have reached EOF before the fence. */
        require(result.streams.stderr.observedBytes == 0, "an untouched stderr lane reported bytes")
        println("[process] inherited-shutdown direct-reaped=1 pre-shutdown=1 stdout=EngineStopped " +
            "prefix=pre observed>=3 stderr=0 callers=2 joined-between=1 faults=0")
    } finally {
        unsafe { flock(held, 8) }
        unsafe { close(held) }
        resumeProcessCaptureExit()
        resumeProcessReferenceReturn()
        try { engine.shutdown() } catch (_: Exception) { () }
    }
}

/*
 * Closing an unscoped pipeline must fail without deregistering: the engine
 * still owns all three ends, so shutdown delivers stdin EOF and reaps the same
 * child. Closing inside a task scope succeeds and leaves the ends closed.
 */
private func processCloseOwnership(helper: String): Unit {
    /*
     * Refusals that must not spawn: a chunk larger than one native payload, and
     * one short in each direction of the reservation a single session needs
     * (three bindings x 8192 bytes, three completions, three bindings).
     */
    let relay = childCommand(helper, ["relay"])
    let pipes = unsafe { ol_test_proc_pipe_calls() }
    let spawns = unsafe { ol_test_proc_spawn_calls() }
    var rejected = 0
    try {
        LinuxProcessEngine(maxChildren: 1, chunkBytes: 4097)
        ()
    } catch (_: IllegalArgumentException) { rejected++ }
    for (limits in [
        EngineLimits(24575, 3, 3),
        EngineLimits(24576, 2, 3),
        EngineLimits(24576, 3, 2)
    ]) {
        armProcessIOCapacity(limits)
        try {
            LinuxProcessEngine(maxChildren: 1)
            ()
        } catch (_: IllegalArgumentException) { rejected++ }
    }
    require(rejected == 4, "a chunk or reservation below the required minimum was accepted")
    println("[process] io-constructor rejected=${rejected} chunk=4097 bytes-1=1 credit-1=1 bind-1=1")
    require(unsafe { ol_test_proc_pipe_calls() } == pipes && unsafe { ol_test_proc_spawn_calls() } == spawns,
        "a rejected construction reached pipe2 or posix_spawn")
    /*
     * An injected next-allocation failure is a real refusal at a known point:
     * the buffers and the native arena were already reserved, nothing has been
     * spawned, and the exact supplied object must come back unchanged.
     */
    let allocationEngine = LinuxProcessEngine(maxChildren: 2, maxCaptureBytes: 16396)
    armProcessQualification()
    let original = IllegalStateException("injected children allocation refusal")
    let allocationPipes = unsafe { ol_test_proc_pipe_calls() }
    let allocationSpawns = unsafe { ol_test_proc_spawn_calls() }
    try {
        failNextProcessChildrenAllocation(original)
        var observed = false
        try {
            allocationEngine.capturePipeline([relay], ByteView.empty, ProcessCaptureLimits(3, 2, 5))
            ()
        } catch (error: Exception) {
            require(refEq(original, error), "the injected allocation failure was replaced")
            observed = true
        }
        require(observed, "the injected allocation failure admitted a session")
        require(unsafe { ol_test_proc_pipe_calls() } == allocationPipes &&
            unsafe { ol_test_proc_spawn_calls() } == allocationSpawns,
            "a refused allocation still reached pipe2 or posix_spawn")
        let (retained, slots, active) = processRollbackLedger()
        require(retained == 0 && slots == 0 && !active,
            "a pre-submit refusal must keep no charge, no session and no committed job")
        let admitted = allocationEngine.capturePipeline([relay], ByteView.empty,
            ProcessCaptureLimits(3, 2, 5)).waitResult()
        require(admitted.childCount == 1 && exitCode(admitted.stage(0).requireExit()) == 0,
            "the same charge was not reusable after the refusal")
        println("[process] allocation refusal=injected original=true pipe2=0 spawn=0 " +
            "charge=returned reused=1 slots=${slots}")
    } finally { allocationEngine.shutdown() }

    let engine = LinuxProcessEngine(maxChildren: 1)
    armProcessQualification()
    try {
        let pipeline = engine.startPipeline([childCommand(helper, ["wait-eof"])])
        var refused = false
        try { pipeline.closeStreams() }
        catch (_: IllegalArgumentException) { refused = true }
        require(refused, "an unscoped closeStreams was allowed")
        require(!pipeline.stdin.direct.isClosed() && !pipeline.stdout.direct.isClosed() &&
            !pipeline.stderr.direct.isClosed(), "a refused closeStreams deregistered an end")
        spawnScoped { pipeline.closeStreams() }.await()
        require(pipeline.stdin.direct.isClosed() && pipeline.stdout.direct.isClosed() &&
            pipeline.stderr.direct.isClosed(), "a scoped closeStreams left an end open")
        pipeline.child(0).waitReaped()
        require(exitCode(pipeline.child(0).waitExit()) == 23, "the same child did not observe stdin EOF")
        println("[process] close-ownership unscoped=refused ends=3 scoped=closed reaped=1 exit=23")
    } finally { engine.shutdown() }
    let (fd, reaps) = finishProcessQualification()
    require(reaps == 1, "close ownership reaped the original child once")
    println("[process] close-ownership reaps=${reaps} endpoints=${fd.size}")
}

/*
 * The completion socket is the only wake source for real pipe completions.
 *
 * Three independent origins are live when it breaks: a capture whose direct
 * child has exited and been reaped while a grandchild holds stdout, a manual
 * child blocked behind the flock gate, and a dedicated healthy child left
 * unreaped. Breaking the socket is a real engine fault: every caller observes
 * the same fault object with its original kind and native status, each original
 * keeps its own exit, and the stop never becomes a fictitious EOF.
 */
private func processStreamFault(helper: String, gatePath: String): Unit {
    let engine = LinuxProcessEngine(maxChildren: 3, maxCaptureBytes: 16396)
    armProcessQualification()
    let path = unsafe { LibC.mallocCString(gatePath) }
    let held = try { unsafe { open(path, 0) } } finally { unsafe { LibC.free(path.getChars()) } }
    require(held >= 0, "could not open stream-fault fixture gate")
    require(unsafe { flock(held, 2) } == 0, "could not hold stream-fault fixture gate")
    var released = false
    try {
        let owner = engine.capturePipeline([childCommand(helper, ["held-stdout", gatePath])],
            ByteView.empty, ProcessCaptureLimits(3, 2, 5))
        let gated = engine.startPipeline([childCommand(helper, ["held-eof", gatePath])])
        let healthy = engine.startPipeline([childCommand(helper, ["relay"])])
        /* The capture's direct child must really be reaped before the fault. */
        require(waitProcessReaps(1), "the capture's direct child was never really reaped")
        require(breakProcessStreamCompletionForQualification() == 0, "could not break the completion socket")
        require(waitProcessAdmissionFenced(), "the private stream fault did not fence admission")
        /*
         * Retirement must not depend on the gated child, which cannot exit while
         * the test holds its door; open it only after every caller has entered.
         */
        let firstDone = Latch()
        let secondDone = Latch()
        let first = spawn {
            try {
                engine.shutdown()
                Option<Exception>.None
            } catch (error: Exception) {
                Some(error)
            } finally {
                firstDone.open()
            }
        }
        let second = spawn {
            try {
                engine.shutdown()
                Option<Exception>.None
            } catch (error: Exception) {
                Some(error)
            } finally {
                secondDone.open()
            }
        }
        require(waitProcessShutdownCallers(2), "both shutdown callers never entered retirement")
        let result = owner.waitResult()
        match (result.streams.stdout.end) {
            case ProcessLaneEnd.EngineStopped => ()
            case _ => throw IllegalStateException("the broken completion socket invented a stdout EOF")
        }
        require(compare(result.streams.stdout.prefix, ByteView("pre")) == EQ,
            "the settled stdout prefix was not the retained head")
        /* A stopped lane may carry its own status, but never a fictitious EOF. */
        if (let Some(lane) <- result.streams.stdout.failure) {
            require(lane.kind == IOErrorKind.Closed || lane.kind == IOErrorKind.Faulted,
                "the stopped lane reported an unrelated terminal status")
        }
        require(!gated.child(0).isReaped(), "the gated child was reaped before its door opened")
        require(!firstDone.isOpen() && !secondDone.isOpen(), "fault shutdown bypassed a live original PID")
        require(unsafe { flock(held, 8) } == 0, "could not release stream-fault fixture gate")
        released = true
        let firstFault = first.get().getOrThrow()
        let secondFault = second.get().getOrThrow()
        require(refEq(firstFault, secondFault), "repeated shutdown produced a different fault object")
        let io = (firstFault as IOException).getOrThrow()
        require(io.kind == IOErrorKind.Faulted && io.nativeStatus != 0,
            "the shared fault lost its kind or the original native status")
        gated.child(0).waitReaped()
        require(exitCode(gated.child(0).waitExit()) == 23, "the gated child lost its real exit")
        healthy.child(0).waitReaped()
        require(exitCode(healthy.child(0).waitExit()) == 0, "the dedicated healthy child lost its real exit")
        let reaps = processReapCount()
        require(reaps == 3, "fault shutdown did not reap each of the three original children once")
        println("[process] stream-fault kind=Faulted native=${io.nativeStatus} shared=1 stdout=EngineStopped " +
            "gated-exit=23 healthy-exit=0 callers=2 reaps=${reaps}")
    } finally {
        if (!released) { unsafe { flock(held, 8) } }
        unsafe { close(held) }
        try { engine.shutdown() } catch (_: Exception) { () }
    }
}

func runProcessScenario(name: String, helper: String, gate: String, clock: ManualClock): Unit {
    match (name) {
        case "process-literal" => literalProcess(helper)
        case "process-backpressure" => processBackpressure(helper, gate, clock)
        case "process-late-eof" => processLateEOF(helper)
        case "process-admission" => processAdmission(helper)
        case "process-attach-rollback" => processAttachRollback(helper)
        case "process-capture-fault" => processCaptureFault(helper)
        case "process-capture-budget" => processCaptureBudget(helper, gate)
        case "process-single-session" => processSingleSession(helper, gate)
        case "process-commit-stop" => processCommitStop(helper, gate)
        case "process-inherited-shutdown" => processInheritedShutdown(helper, gate)
        case "process-close-ownership" => processCloseOwnership(helper)
        case "process-stream-fault" => processStreamFault(helper, gate)
        case _ => throw IllegalArgumentException("Unknown process scenario ${name}")
    }
}
