package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.env.Args
import oros.io.{IOErrorKind, IOOptions, Operation, hostLedgerForQualification}
import oros.path.Path
import oros.process.{ProcessCaptureLimits, ProcessCommand, ProcessExit, ProcessOutput}
import oros_linux.{LinuxProcessEngine, afterProcessBeforeCommit}

func processSixLanes(helper: String): Unit {
    for (closing in [false, true]) {
        // A spare PID credit distinguishes whole-session refusal from PID exhaustion.
        let engine = LinuxProcessEngine(maxChildren: 3, maxSessions: Some(2))
        try {
            let cmd = ProcessCommand(Path(helper), Args("fixture", ["duplex-byte"]))
            let a = engine.startPipeline([cmd])
            let b = engine.startPipeline([cmd])
            spawnScoped {
                var held = false
                try {
                    require(unsafe { ol_test_stream_read_barrier_arm_point(1) } == 0, "could not arm native permit")
                    held = true
                    let outputs = Array<Array<Byte>>(4, { _ => Array<Byte>(1, repeat: 0x58) })
                    let options = IOOptions()
                    let reads = [a.stdout.async.reader.getOrThrow().read(outputs[0], options: options),
                        a.stderr.async.reader.getOrThrow().read(outputs[1], options: options),
                        b.stdout.async.reader.getOrThrow().read(outputs[2], options: options),
                        b.stderr.async.reader.getOrThrow().read(outputs[3], options: options)]
                    require(unsafe { ol_test_stream_read_barrier_wait(5000) } == 1, "first read never reached permit")
                    let writes = [a.stdin.async.writer.getOrThrow().write(ByteView("A"), options: options),
                        b.stdin.async.writer.getOrThrow().write(ByteView("B"), options: options)]
                    let (credits, bytes) = hostLedgerForQualification()
                    require(credits == 6 && bytes == 49152, "not all six directions hold an ordinary reservation")
                    for (op in reads) { require(!op.isCompleted, "read was not held") }
                    for (op in writes) { require(!op.isCompleted, "write was not held") }
                    expectIO(IOErrorKind.Busy, 0, { =>
                        b.stderr.direct.reader.getOrThrow().read(Array<Byte>(1, repeat: 0), options: options); ()
                    })
                    let before = unsafe { ol_test_proc_spawn_calls() }
                    let pipes = unsafe { ol_test_proc_pipe_calls() }
                    expectIO(IOErrorKind.Busy, 0, { => engine.startPipeline([cmd]); () })
                    require(before == unsafe { ol_test_proc_spawn_calls() } && pipes == unsafe { ol_test_proc_pipe_calls() },
                        "unadmitted session allocated pipes or spawned a child")
                    let terminal: Option<Operation<Unit>> = if (closing) { Some(a.stderr.async.abort()) } else { None }
                    if (let Some(op) <- terminal) { require(!op.isCompleted, "close returned before the original") }
                    require(unsafe { ol_test_stream_read_barrier_resume() } == 0, "could not release first permit")
                    held = false
                    for (op in writes) { require(op.await() == 1, "wrong accepted stdin") }
                    require(reads[0].await() == 1 && outputs[0][0] == 0x41, "wrong first stdout")
                    require(reads[2].await() == 1 && reads[3].await() == 1 && outputs[2][0] == 0x42 &&
                        outputs[3][0] == 0x42, "second session did not make independent progress")
                    if (let Some(op) <- terminal) {
                        op.await()
                        require(a.stderr.direct.isClosed(), "terminal credit did not retire the first stderr")
                    } else {
                        require(reads[1].await() == 1 && outputs[1][0] == 0x41, "wrong first stderr")
                    }
                    println("[process] six-directions=6 bytes=${bytes} duplicate=Busy third=Busy zero-spawn=true control=${closing}")
                } finally {
                    if (held) { unsafe { ol_test_stream_read_barrier_resume(); () } }
                    try { a.closeStreams() } finally { b.closeStreams() }
                }
            }.await()
        } finally { engine.shutdown() }
    }
}

private func checkFullOutput(output: ProcessOutput, fill: Byte, tail: Byte): Unit {
    require(output.observedBytes == 4097 && output.prefix.size == 4097 && !output.overflow &&
        output.failure.isNone() && output.refusal.isNone() && output.releaseFailure.isNone(),
        "a full output pipe lost its exact bytes or terminated in error")
    for (i in 0..4096) { require(output.prefix[i] == fill, "wrong full-pipe payload") }
    require(output.prefix[4096] == tail, "post-EAGAIN byte did not survive the drain")
}

func processSingleSession(helper: String, fifo: String): Unit {
    let engine = LinuxProcessEngine(maxChildren: 1, maxCaptureBytes: 24579)
    try {
        let path = unsafe { LibC.mallocCString(fifo) }
        let fd = try { unsafe { open(path, 0x80002) } } finally { unsafe { LibC.free(path.getChars()) } }
        require(fd >= 0, "cannot open pressure FIFO")
        try {
            let marker = Array<Byte>(1, repeat: 0)
            afterProcessBeforeCommit({ capturing =>
                require(capturing, "unexpected manual pipeline")
                let count = unsafe {
                    let pin = acquireArrayRawData(marker)
                    try { read(fd, pin.pointer, 1) } finally { releaseArrayRawData(pin) }
                }
                require(count == 1 && marker[0] == 0x46, "child did not observe both output pipes full")
            })
            let cmd = ProcessCommand(Path(helper), Args("fixture", ["single-capacity", fifo]))
            let result = engine.capturePipeline([cmd], ByteView(Array<Byte>(8193, repeat: 0x49)),
                ProcessCaptureLimits(4097, 4097, 8194)).waitResult()
            match (result.stage(0).requireExit()) {
                case Exited(code) => require(code == 34, "child did not verify full stdin, its contents and EOF")
                case Signalled(_) => throw IllegalStateException("capacity child was signalled")
            }
            let lanes = result.streams
            require(lanes.stdinBytes == 8193 && lanes.stdinFailure.isNone() && lanes.stdinRefusal.isNone() &&
                lanes.stdinReleaseFailure.isNone(), "single-session input did not retire successfully")
            checkFullOutput(lanes.stdout, 0x4f, 0x21)
            checkFullOutput(lanes.stderr, 0x45, 0x3f)
            println("[process] single-capacity stdin=${lanes.stdinBytes}/4096 stdout=${lanes.stdout.observedBytes} " +
                "stderr=${lanes.stderr.observedBytes} full=EAGAIN,EAGAIN exit=34")
        } finally { unsafe { close(fd); () } }
    } finally { engine.shutdown() }
}
