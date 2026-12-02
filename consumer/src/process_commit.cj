package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.env.Args
import oros.io.{IOException, IOErrorKind}
import oros.path.Path
import oros.process.{PreparedProcessCapture, ProcessCapture, ProcessCaptureBuffers, ProcessCaptureLimits,
    ProcessCommand, ProcessExit, ProcessPipeline}
import oros_linux.{LinuxProcessEngine, afterProcessAfterCommit, afterProcessAttachmentFailure, afterProcessBeforeCommit,
    armProcessQualification, finishProcessQualification, processObservedDescriptors, processRollbackLedger,
    waitProcessAdmissionFenced, waitProcessCaptureTaskExits, waitProcessShutdownCallers}

foreign {
    func pread(fd: Int32, buf: CPointer<UInt8>, size: Int64, offset: Int64): Int64
    func pwrite(fd: Int32, buf: CPointer<UInt8>, size: Int64, offset: Int64): Int64
    func ol_test_reuse_free_fd(source: Int32, number: Int32): Int32
}

private enum CommitOutcome {
    | Manual(ProcessPipeline)
    | Captured(ProcessCapture)
    | Refusal(Exception)
}

private func commitMark(fd: Int32, reset: Bool): Byte {
    let buf = Array<Byte>(1, repeat: 0x3f)
    let count = unsafe {
        let pin = acquireArrayRawData(buf)
        try {
            if (reset) { pwrite(fd, pin.pointer, 1, 0) } else { pread(fd, pin.pointer, 1, 0) }
        } finally { releaseArrayRawData(pin) }
    }
    require(count == 1, "could not access the real child's pipe-EOF marker")
    buf[0]
}

private func commitExit(exit: ProcessExit): Unit {
    match (exit) {
        case Exited(code) => require(code == 23, "child did not observe genuine EOF after its gate")
        case Signalled(code) => throw IllegalStateException("child was signalled: ${code}")
    }
}

private func commitWindow(helper: String, gatePath: String, capturing: Bool, commitFirst: Bool, earlier: Bool): Unit {
    let path = unsafe { LibC.mallocCString(gatePath) }
    let fd = try { unsafe { open(path, 2) } } finally { unsafe { LibC.free(path.getChars()) } }
    require(fd >= 0, "could not open child gate")
    let engine = LinuxProcessEngine(maxChildren: 1)
    let entered = Latch()
    let proceed = Latch()
    let shutdownReturned = Latch()
    let original = IllegalStateException("first stdout attachment failure")
    let replacements = Array<Int32>(3, repeat: -1)
    try {
        require(unsafe { flock(fd, 2) } == 0, "could not hold the original child")
        commitMark(fd, true)
        armProcessQualification(failure: if (earlier) { Some(original) } else { None })
        let parked = { kind: Bool =>
            require(kind == capturing, "parked the wrong final commit")
            entered.open()
            proceed.wait()
        }
        if (earlier) { afterProcessAttachmentFailure({ => parked(capturing) }) }
        else if (commitFirst) { afterProcessAfterCommit(parked) }
        else { afterProcessBeforeCommit(parked) }
        let cmd = ProcessCommand(Path(helper), Args("held child", ["held-eof", gatePath]))
        let before = unsafe { ol_test_proc_spawn_calls() }
        let submitter = spawn {
            try {
                if (capturing) {
                    let input = if (commitFirst) { ByteView.empty } else { ByteView("never submitted") }
                    CommitOutcome.Captured(engine.capturePipeline([cmd], input, ProcessCaptureLimits(1, 1, 2)))
                } else { CommitOutcome.Manual(engine.startPipeline([cmd])) }
            } catch (error: Exception) { CommitOutcome.Refusal(error) }
        }
        entered.wait()
        require(unsafe { ol_test_proc_spawn_calls() } == before + 1, "final commit window preceded the real spawn")
        let stopping = spawn { try { engine.shutdown() } finally { shutdownReturned.open() } }
        try {
            require(waitProcessAdmissionFenced() && waitProcessShutdownCallers(1), "owner never fenced the live admission")
            require(!shutdownReturned.isOpen(), "shutdown passed the held preparation")
            proceed.open()
            let outcome = submitter.get()
            if (!commitFirst) {
                match (outcome) {
                    case Refusal(error) =>
                        if (earlier) { require(refEq(error, original), "fence replaced earlier attachment error") }
                        else {
                            let io = (error as IOException).getOrThrow()
                            require(io.kind == IOErrorKind.Closed && io.transferred == 0, "wrong stop-first refusal")
                        }
                    case _ => throw IllegalStateException("stop-first published a handle")
                }
                let (bytes, sessions, resultActive) = processRollbackLedger()
                require(bytes == 0 && sessions == 0 && !resultActive, "setup refused before returning its reservations")
                if (capturing && !earlier) { require(waitProcessCaptureTaskExits(1), "prestart capture did not exit") }
                let released = processObservedDescriptors()
                for (i in 0..released.size) {
                    let end = released[i]
                    require(end > 2 && unsafe { ol_test_fd_is_open(end) } == 0, "setup refused before physical end retirement")
                    replacements[i] = unsafe { ol_test_reuse_free_fd(fd, end) }
                    require(replacements[i] == end, "could not claim the returned descriptor number")
                }
            }
            require(!shutdownReturned.isOpen() && commitMark(fd, false) == 0x3f, "shutdown consumed a still-held PID")
            require(unsafe { flock(fd, 8) } == 0, "could not release original PID")
            stopping.get()
            require(commitMark(fd, false) == 0x45, "rollback activated stdin or failed to release it")
            if (!commitFirst) {
                for (replacement in replacements) {
                    require(commitMark(replacement, false) == 0x45, "late retirement closed a replacement")
                }
                println("[process] rollback-fds capture=${capturing} earlier=${earlier} reused=${replacements.size} marker=EOF")
            }
            if (commitFirst) {
                match (outcome) {
                    case Manual(handle) =>
                        require(!capturing && handle.childCount == 1 && handle.child(0).isReaped() &&
                            handle.stdin.direct.isClosed() && handle.stdout.direct.isClosed() && handle.stderr.direct.isClosed(),
                            "the committed manual handle lost a stream or child")
                        commitExit(handle.child(0).waitExit())
                    case Captured(handle) =>
                        let result = handle.waitResult()
                        require(capturing && result.childCount == 1 && result.streams.stdinBytes == 0 &&
                            result.streams.stdout.observedBytes == 0 && result.streams.stderr.observedBytes == 0,
                            "the committed capture lost its result")
                        commitExit(result.stage(0).requireExit())
                    case Refusal(error) => throw error
                }
            }
            let (_, reaps) = finishProcessQualification()
            require(reaps == 1, "the original PID was not reaped once")
            println("[process] final-commit capture=${capturing} commit-first=${commitFirst} earlier=${earlier} child=EOF reaps=${reaps}")
        } finally { proceed.open(); unsafe { flock(fd, 8) } }
    } finally {
        proceed.open()
        for (replacement in replacements) { if (replacement >= 0) { unsafe { close(replacement); () } } }
        unsafe { close(fd) }
        engine.shutdown()
    }
}

private func prestartAwait(helper: String): Unit {
    let engine = LinuxProcessEngine(maxChildren: 1)
    try {
        let cmd = ProcessCommand(Path(helper), Args("fixture", ["duplex-byte"]))
        let pipe = engine.startPipeline([cmd])
        spawnScoped {
            let buffers = ProcessCaptureBuffers(ByteView("K"), ProcessCaptureLimits(1, 1, 2), 1)
            let capture = PreparedProcessCapture(pipe.stdin, pipe.stdout, pipe.stderr, buffers)
            try {
                var refused = false
                try { capture.awaitStreams(); () } catch (_: IllegalStateException) { refused = true }
                require(refused, "prestart await did not refuse")
                capture.activate()
                let streams = capture.awaitStreams()
                require(streams.stdinBytes == 1 && streams.stdout.observedBytes == 1 &&
                    streams.stderr.observedBytes == 1 && streams.stdout.prefix[0] == 0x4b &&
                    streams.stderr.prefix[0] == 0x4b, "prestart refusal consumed the capture")
                match (pipe.child(0).waitExit()) {
                    case Exited(code) => require(code == 0, "child did not receive and return the byte")
                    case Signalled(_) => throw IllegalStateException("duplex child was signalled")
                }
                pipe.child(0).waitReaped()
                println("[process] prestart-await=refused activated=1 stdout=K stderr=K exit=0 reaped=true")
            } finally {
                capture.discard()
                pipe.closeStreams()
            }
        }.await()
    } finally { engine.shutdown() }
}

func processCommitStop(helper: String, gatePath: String): Unit {
    prestartAwait(helper)
    for (capturing in [false, true]) {
        for (commitFirst in [false, true]) { commitWindow(helper, gatePath, capturing, commitFirst, false) }
    }
    commitWindow(helper, gatePath, true, false, true)
}
