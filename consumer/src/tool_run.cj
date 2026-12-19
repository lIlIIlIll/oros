package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.env.{Args, Environment}
import oros.io.{IOErrorKind, IOOptions}
import oros.path.Path
import oros.process.{ProcessCaptureLimits, ProcessExit, ProcessLaunchError, ToolEnd, ToolLimits, ToolProgram, ToolResult}
import oros.process.{PreparedProcessCapture, ProcessCaptureBuffers, ProcessCommand}
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import std.fs.{Directory, File, remove}
import oros.process.{ProcessWaitError, ProcessLaneEnd}
import oros_linux.{LinuxProcessEngine, armProcessQualification, finishProcessQualification, afterProcessAfterCommit,
    beforeToolSubmission, waitProcessAdmissionFenced}

foreign {
    func ol_test_tool_counter(event: Int32): Int32
    func chmod(path: CString, mode: UInt32): Int32
    func ol_test_tool_park(): Unit
    func ol_test_tool_entered(): Unit
    func ol_test_tool_subreaper(): Int32
    func ol_test_tool_collect(control: CString, escaped: Int32): Int32
}

private func toolExit(result: ToolResult, expected: Int32): Unit {
    require(result.controlError.isNone(), "unexpected group control error")
    match (result.capture.stage(0).requireExit()) {
        case ProcessExit.Exited(code) => require(code == expected, "unexpected child exit ${code}")
        case _ => throw IllegalStateException("expected normal exit")
    }
}

private class ToolCases {
    let clock = SystemClock()
    let engine: LinuxProcessEngine
    let helper: String
    let caps = ToolLimits(ProcessCaptureLimits(3, 0, 3), 5, 8)

    init(helper: String) {
        this.helper = helper
        engine = LinuxProcessEngine(maxChildren: 1, clock: clock)
    }

    func options(): IOOptions { IOOptions().withTimeout(4 * Duration.second, clock) }

    func run(args: Array<String>): ToolResult {
        engine.runTool(ToolProgram.Absolute(Args(helper, args)), Environment.empty(), ByteView.empty, caps,
            options: options())
    }

    func paths(): Unit {
        let base = Path(helper).parent.getOrThrow().toString()
        let program = ToolProgram.SearchPath(Args("process-child", ["tool-args", "", ";$HOME *"]), base)
        for (path in ["missing:", ".", ":missing"]) {
            let env = Environment.empty().extended("PATH", path)
            let result = engine.runTool(program, env, ByteView.empty, caps, options: options())
            toolExit(result, 127)
        }
        let before = unsafe { ol_test_proc_spawn_calls() }
        let pipes = unsafe { ol_test_proc_pipe_calls() }
        try {
            engine.runTool(program, Environment.empty(), ByteView.empty, caps, options: options())
            throw IllegalStateException("searched ambient PATH")
        } catch (e: ProcessLaunchError) { require(e.stage == 0 && e.nativeStatus == 2, "missing PATH") }
        let absolute = ToolProgram.Absolute(Args(helper, ["wait-eof"]))
        for (invalid in [IOOptions(), IOOptions(deadline: Some(ManualClock().now()))]) {
            try {
                engine.runTool(absolute, Environment.empty(), ByteView.empty, caps, options: invalid)
                throw IllegalStateException("invalid deadline accepted")
            } catch (_: IllegalArgumentException) { () }
        }
        let tooLarge = ToolLimits(ProcessCaptureLimits(1048576, 0, 1048576), 1048576, 1048576)
        expectIO(IOErrorKind.LimitExceeded, 0, { =>
            engine.runTool(absolute, Environment.empty(), ByteView.empty, tooLarge, options: options()); ()
        })
        let source = CancellationSource()
        source.cancel()
        expectIO(IOErrorKind.Cancelled, 0, { =>
            engine.runTool(program, Environment.empty(), ByteView.empty, caps,
                options: IOOptions(token: source.token).withTimeout(Duration.second, clock)); ()
        })
        expectIO(IOErrorKind.TimedOut, 0, { =>
            engine.runTool(program, Environment.empty(), ByteView.empty, caps, options: IOOptions(deadline: Some(clock.now()))); ()
        })
        for (name in ["", "a/b", "x\u{0}y"]) {
            try {
                engine.runTool(ToolProgram.SearchPath(Args(name, []), base), Environment.empty(), ByteView.empty,
                    caps, options: options())
                throw IllegalStateException("accepted invalid name")
            } catch (_: IllegalArgumentException) { () }
        }
        require(unsafe { ol_test_proc_spawn_calls() } == before && unsafe { ol_test_proc_pipe_calls() } == pipes,
            "refusal reached pipe or spawn")
    }

    func pathErrors(control: String): Unit {
        let parent = Path(control).parent.getOrThrow().toString()
        let directory = Directory.createTemp(parent).toString()
        let candidate = directory + "/process-child"
        let base = Path(helper).parent.getOrThrow().toString()
        let program = ToolProgram.SearchPath(Args("process-child", ["wait-eof"]), base)
        let search = { path: String =>
            engine.runTool(program, Environment.empty().extended("PATH", path), ByteView.empty, caps, options: options())
        }
        try {
            File.writeTo(candidate, "exit 77\\n".toArray())
            // Native name only lives for these synchronous mode changes.
            let text = unsafe { LibC.mallocCString(candidate) }
            try {
                require(unsafe { chmod(text, 0x180) } == 0, "permission fixture")
                toolExit(search(directory + ":"), 23)
                try { search(directory + ":missing"); throw IllegalStateException("lost EACCES") }
                catch (error: ProcessLaunchError) { require(error.nativeStatus == 13, "permission precedence") }
                require(unsafe { chmod(text, 0x1c0) } == 0, "executable fixture")
                try { search(directory + ":"); throw IllegalStateException("retried ENOEXEC") }
                catch (error: ProcessLaunchError) { require(error.nativeStatus == 8, "expected ENOEXEC") }
            } finally { unsafe { LibC.free(text.getChars()) } }
        } finally { remove(directory, recursive: true) }
    }

    func callbackFailure(): Unit {
        let failure = IllegalStateException("rejected notification")
        let buffers = ProcessCaptureBuffers.forTool(ByteView(Array<Byte>(262144, repeat: 0)), caps, 4096,
            { _ => throw failure })
        let pipe = engine.startPipeline([ProcessCommand(Path(helper), Args(helper, ["tool-callback"]))])
        try {
            let pumps = PreparedProcessCapture(pipe.stdin, pipe.stdout, pipe.stderr, buffers)
            pumps.activate()
            try {
                pumps.awaitStreams()
                throw IllegalStateException("missing callback failure")
            } catch (caught: IllegalStateException) {
                require(refEq(caught, failure), "callback failure identity")
            }
            require(pipe.stdin.direct.isClosed() && pipe.stdout.direct.isClosed() && pipe.stderr.direct.isClosed(),
                "callback failure left a live pipe")
            match (pipe.child(0).waitExit(options: options())) {
                case ProcessExit.Exited(0) => ()
                case _ => throw IllegalStateException("callback peer did not observe both withdrawals")
            }
            pipe.child(0).waitReaped(options: options())
        } finally { pipe.closeStreams() }
    }

    func outputs(): Unit {
        let large = ToolLimits(caps.retain, 262144, 524288)
        let duplex = engine.runTool(ToolProgram.Absolute(Args(helper, ["tool-duplex"])), Environment.empty(),
            ByteView(Array<Byte>(262144, repeat: 0)), large, options: options())
        toolExit(duplex, 0)
        let lanes = duplex.capture.streams
        require(lanes.stdinBytes == 262144 && lanes.stdout.observedBytes == 262144 && lanes.stderr.observedBytes == 262144,
            "incomplete duplex transfer")
        let exact = run(["tool-exact"])
        toolExit(exact, 0)
        let out = exact.capture.streams.stdout
        let err = exact.capture.streams.stderr
        require(out.observedBytes == 5 && err.observedBytes == 3 && out.prefix.size == 3 && err.prefix.size == 0 &&
            out.overflow && err.overflow && String.fromUtf8(out.prefix.toArray()) == "abc", "retention vs hard limits")
        let reason = match (exact.end) {
            case ToolEnd.Finished => "Finished"
            case _ => throw IllegalStateException("exact output limit stopped the tool")
        }
        let overflow = if (out.overflow && err.overflow) { 1 } else { 0 }
        println("[tool] stdout=${out.observedBytes} stderr=${err.observedBytes} retained=${out.prefix.size},${err.prefix.size} overflow=${overflow} end=${reason}")
        let combined = run(["tool-error"])
        require(combined.capture.streams.stderr.observedBytes == 9, "unretained output not counted")
        match (combined.end) {
            case ToolEnd.OutputLimit => ()
            case _ => throw IllegalStateException("combined output limit missing")
        }
    }

    func control(): Unit {
        unsafe { ol_test_tool_counter(0) }
        let limited = run(["tool-limit"])
        match ((limited.end, limited.capture.stage(0).requireExit())) {
            case (ToolEnd.StdoutLimit, ProcessExit.Signalled(9)) => ()
            case _ => throw IllegalStateException("ignored TERM did not escalate")
        }
        let term = unsafe { ol_test_tool_counter(1) }
        let kill = unsafe { ol_test_tool_counter(2) }
        let release = unsafe { ol_test_tool_counter(3) }
        let reaped = unsafe { ol_test_tool_counter(4) }
        let late = unsafe { ol_test_tool_counter(5) }
        require(term == 1 && kill == 1 && release == 1 && reaped == 1 && late == 0, "wrong signal custody")
        println("[tool] term=${term} kill=${kill} reaped=${reaped} after-release=${late}")
        toolExit(run(["wait-eof"]), 23)
    }

    func descendants(control: String): Unit {
        require(unsafe { ol_test_tool_subreaper() } == 0, "subreaper unavailable")
        for (escape in [0i32, 1i32]) {
            let mode = if (escape == 0) { "tool-held" } else { "tool-escape" }
            // The test process owns this native copy until the adopted child is joined.
            let path = unsafe { LibC.mallocCString(control) }
            let result = try { run([mode, control]) } finally {
                let signal = try { unsafe { ol_test_tool_collect(path, escape) } }
                    finally { unsafe { LibC.free(path.getChars()) } }
                require(signal == (if (escape == 0) { 15 } else { 9 }), "descendant ownership")
            }
            toolExit(result, 0)
            if (escape == 1) {
                require(result.capture.streams.stdout.end == ProcessLaneEnd.EngineStopped &&
                    result.capture.streams.stderr.end == ProcessLaneEnd.EngineStopped, "withdrawn lane reported EOF")
            }
            match (result.end) {
                case ToolEnd.DrainTimeout => ()
                case _ => throw IllegalStateException("forced drain reported complete")
            }
        }
    }
}

private class ToolDetachClock <: Clock {
    let clock = SystemClock()
    let failure = ProcessLaunchError(0, 2)
    public func now(): MonotonicInstant { clock.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        ToolDetachFailure(clock.scheduleWake(at, onDue), failure)
    }
}

private class ToolDetachFailure <: WakeToken {
    let wake: WakeToken
    let failure: ProcessLaunchError
    init(wake: WakeToken, failure: ProcessLaunchError) {
        this.wake = wake
        this.failure = failure
    }
    public func cancelWake(): Unit { wake.cancelWake(); throw failure }
}

private func toolMustNotRetry(helper: String): Unit {
    let clock = ToolDetachClock()
    let engine = LinuxProcessEngine(maxChildren: 1, clock: clock)
    let program = ToolProgram.SearchPath(Args("process-child", ["wait-eof"]), Path(helper).parent.getOrThrow().toString())
    let caps = ToolLimits(ProcessCaptureLimits(0, 0, 0), 0, 0)
    let before = unsafe { ol_test_proc_spawn_calls() }
    try {
        engine.runTool(program, Environment.empty().extended("PATH", ":"), ByteView.empty, caps,
            options: IOOptions().withTimeout(3 * Duration.second, clock))
        throw IllegalStateException("lost timer retirement failure")
    } catch (error: ProcessLaunchError) {
        require(refEq(error, clock.failure) && unsafe { ol_test_proc_spawn_calls() } == before + 1,
            "a post-launch failure retried the command")
    } finally { engine.shutdown() }
}

private func toolBeforeClaim(helper: String): Unit {
    let clock = ManualClock()
    let engine = LinuxProcessEngine(maxChildren: 1, clock: clock)
    let caps = ToolLimits(ProcessCaptureLimits(0, 0, 0), 0, 0)
    let program = ToolProgram.Absolute(Args(helper, ["wait-eof"]))
    try {
        let deferred = CancellationSource()
        let publication = deferred.preparePublication()
        let spawns = unsafe { ol_test_proc_spawn_calls() }
        beforeToolSubmission({ => require(publication.publish(), "deferred stop did not win") })
        try {
            spawnScoped {
                expectIO(IOErrorKind.Cancelled, 0, { =>
                    engine.runTool(program, Environment.empty(), ByteView.empty, caps,
                        options: IOOptions(token: deferred.token, deadline: Some(clock.now() + Duration.minute))); ()
                })
            }.await()
        } finally { publication.deliver() }
        require(unsafe { ol_test_proc_spawn_calls() } == spawns, "undelivered cancellation still spawned")
        for (expire in [false, true]) {
            let attempts = unsafe { ol_test_proc_spawn_calls() }
            let source = CancellationSource()
            let options = IOOptions(token: source.token, deadline: Some(clock.now() + Duration.second))
            unsafe { ol_test_tool_park() }
            let owner = spawnScoped {
                expectIO(if (expire) { IOErrorKind.TimedOut } else { IOErrorKind.Cancelled }, 0, { =>
                    engine.runTool(program, Environment.empty(), ByteView.empty, caps, options: options); ()
                })
            }
            unsafe { ol_test_tool_entered() }
            if (expire) { clock.advance() } else { source.cancel() }
            owner.await()
            require(unsafe { ol_test_proc_spawn_calls() } == attempts, "stopped before claim but still spawned")
        }
    } finally { engine.shutdown() }
}

private func toolAttachRollback(helper: String): Unit {
    let cases = ToolCases(helper)
    let failure = IllegalStateException("attachment failure")
    armProcessQualification(failure: Some(failure))
    try {
        try { cases.run(["tool-limit"]); throw IllegalStateException("accepted failed attachment") }
        catch (error: IllegalStateException) { require(refEq(error, failure), "rollback lost original failure") }
        let (_, reaped) = finishProcessQualification()
        require(reaped == 1, "attachment rollback did not reap")
        toolExit(cases.run(["wait-eof"]), 23)
    } finally { cases.engine.shutdown() }
}

private func toolShutdown(helper: String): Unit {
    let cases = ToolCases(helper)
    let entered = Latch()
    let proceed = Latch()
    armProcessQualification()
    afterProcessAfterCommit({ _ => entered.open(); proceed.wait() })
    let task = spawnScoped { cases.run(["tool-park"]) }
    entered.wait()
    let stopping = spawn { cases.engine.shutdown() }
    try {
        require(waitProcessAdmissionFenced(), "missing admission fence")
    } finally { proceed.open() }
    let result = task.await()
    stopping.get()
    match (result.end) {
        case ToolEnd.EngineStopped => ()
        case _ => throw IllegalStateException("shutdown did not interrupt owned tool")
    }
    let (_, reaps) = finishProcessQualification()
    require(reaps == 1, "shutdown lost tool reap")
}

private func toolLostWait(helper: String): Unit {
    let cases = ToolCases(helper)
    require(unsafe { ol_test_wait_gate_arm_any() } == 0, "arm wait gate")
    require(unsafe { ol_test_wait_gate_steal_before() } == 0, "arm wait theft")
    let failure = try {
        cases.run(["wait-eof"])
        throw IllegalStateException("reported stolen wait as reaped")
    } catch (error: ProcessWaitError) { error }
    require(failure.nativeStatus == 10 && unsafe { ol_test_observation_reaps() } == 1, "wait ownership")
    try { cases.engine.shutdown(); throw IllegalStateException("lost wait not reported") }
    catch (error: ProcessWaitError) { require(refEq(error, failure), "shutdown replaced wait failure") }
}

func processToolRun(helper: String, control: String): Unit {
    let cases = ToolCases(helper)
    try {
        spawnScoped {
            cases.paths()
            cases.pathErrors(control)
            cases.callbackFailure()
            cases.outputs()
            cases.control()
            cases.descendants(control)
        }.await()
    } finally { cases.engine.shutdown() }
    toolBeforeClaim(helper)
    spawnScoped { toolMustNotRetry(helper) }.await()
    spawnScoped { toolAttachRollback(helper) }.await()
    toolShutdown(helper)
    spawnScoped { toolLostWait(helper) }.await()
}
