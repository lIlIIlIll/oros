/*
 * `PROC-EXIT` windows: the original process exit, each standard lane's real
 * end, and the reaping `waitpid` are three independent facts.
 *
 * Every round uses the existing fixture (`consumer/native/process_observer_child.c`)
 * and only real kernel events as ordering facts:
 *
 *   exit-held <control> <lane> <gate>
 *                         The child writes its marker on the held lane, forks a
 *                         descendant that keeps only that lane, and exits 5 once
 *                         stdin receives 'G'. So the direct PID's exit is
 *                         observable while the held lane is still undecided and
 *                         the other lane already reached its real EOF.
 *   hold <control> <lane> <gate>
 *                         Both of the direct child's own copies are closed and a
 *                         descendant keeps the named lane. The other lane is a
 *                         real EOF while that PID provably lives; 'R' makes the
 *                         descendant drop the held lane; 'Q' ends the child
 *                         with 7.
 *   both-eof <control> <gate>
 *                         Both lanes reach real EOF while the child is alive and
 *                         only its own stdin ('R' then 'Q') can end it.
 *
 * The qualification gate (`process_wait_gate.c`) wraps `waitpid` only, so
 * `waitid(WEXITED|WNOWAIT)` seals the exit first and the gate parks the reap.
 * Each round therefore asserts, in this order: the held lane really reached a
 * kernel EAGAIN, the exit record is delivered while `isReaped` is false and the
 * gate consumed nothing, the parked lane ends only when the descendant (or the
 * child's own stdin) releases it, and one gate release consumes the PID exactly
 * once.
 *
 * `control` is the fixture's scratch file and, in the same run, the real
 * `flock` gate: the harness holds `LOCK_EX` before spawning, so the fixture's
 * descendant cannot close its lane until the harness releases it. Marker bytes
 * (offset 10 'L', 11 'E') are only read after the exit, when every write of the
 * round has already happened.
 */
package oros_consumer

import oros.bytes.ByteView
import oros.concurrent.{ScopeTask, spawnScoped}
import oros.env.Args
import oros.io.{DirectReader, IOOptions}
import oros.path.Path
import oros.process.{ProcessCommand, ProcessExit, ProcessPipeline}
import oros_linux.{LinuxProcessEngine, armProcessQualification, processObservedDescriptors}

/* `open`, `flock`, `pread`/`pwrite` and `close` are already declared
 * package-wide by `process_matrix.cj`, `process_commit.cj` and
 * `stream_e2e.cj`; redeclaring them here would be an ambiguous match. The gate
 * entries below are this scenario's own names (process_wait_gate.c), so this
 * file stays independent of the other scenarios' `foreign` blocks. */
foreign {
    func ol_test_exit_window_arm_any(): Int32
    func ol_test_exit_window_held(timeoutMs: Int32): Int32
    func ol_test_exit_window_release(): Int32
    func ol_test_exit_window_reaps(): Int32
    func ol_test_exit_window_fd_open(fd: Int32): Int32
}

private let WindowMarker: Byte = 0x48
private let HoldExit: Int32 = 5
private let FullHoldExit: Int32 = 7

private func windowCommand(helper: String, args: Array<String>): ProcessCommand {
    ProcessCommand(Path(helper), Args("fixture", args))
}

private func windowExit(result: ProcessExit, expected: Int32, lane: String): Unit {
    match (result) {
        case Exited(code) => require(code == expected, "${lane}: the original exit changed")
        case Signalled(signal) => throw IllegalStateException("${lane}: the original child was signalled (${signal})")
    }
}

private func openWindowGate(control: String): Int32 {
    let path = unsafe { LibC.mallocCString(control) }
    let fd = try { unsafe { open(path, 2) } } finally { unsafe { LibC.free(path.getChars()) } }
    require(fd >= 0, "could not open the window gate")
    require(unsafe { flock(fd, 2) } == 0, "could not hold the window gate")
    fd
}

private func clearWindowMarks(fd: Int32): Unit {
    let marks = Array<Byte>(3, repeat: 0x3f)
    let count = unsafe {
        let pin = acquireArrayRawData(marks)
        try { pwrite(fd, pin.pointer, 3, 10) } finally { releaseArrayRawData(pin) }
    }
    require(count == 3, "could not pre-clear the fixture marks")
}

private func windowMark(fd: Int32, offset: Int64, expected: Byte, lane: String): Unit {
    let buf = Array<Byte>(1, repeat: 0x3f)
    let count = unsafe {
        let pin = acquireArrayRawData(buf)
        try { pread(fd, pin.pointer, 1, offset) } finally { releaseArrayRawData(pin) }
    }
    require(count == 1 && buf[0] == expected, "${lane}: the fixture did not record its ordered mark")
}

/* Exactly the fixture's one marker byte; the next read is the one the gate
 * later observes as a real EAGAIN, so this round cannot pass on a closed lane. */
private func readMarker(reader: DirectReader, lane: String): Unit {
    let buf = Array<Byte>(1, repeat: 0x58)
    let count = reader.read(buf, options: IOOptions())
    require(count == 1 && buf[0] == WindowMarker, "${lane}: the held lane's first byte is not its marker")
}

/* The exact prefix, then a real EOF that leaves the destination untouched. */
private func readExactEnd(reader: DirectReader, expected: ByteView, lane: String): Unit {
    var seen: Int64 = 0
    while (seen < expected.size) {
        let buf = Array<Byte>(expected.size - seen, repeat: 0x58)
        let count = reader.read(buf, options: IOOptions())
        require(count > 0 && count <= expected.size - seen, "${lane}: the lane ended before its exact prefix")
        for (i in 0..count) {
            require(buf[i] == expected[seen + i], "${lane}: the lane returned a different byte")
        }
        seen += count
    }
    let extra = Array<Byte>(1, repeat: 0x58)
    require(reader.read(extra, options: IOOptions()) == 0, "${lane}: the lane produced bytes after its exact prefix")
    require(extra[0] == 0x58, "${lane}: a terminal read rewrote its destination")
}

private func awaitLaneEnd(reader: DirectReader, ended: Latch): Unit {
    let buf = Array<Byte>(2, repeat: 0x58)
    let count = reader.read(buf, options: IOOptions())
    require(count == 0 && buf[0] == 0x58 && buf[1] == 0x58, "the released lane did not end as an exact EOF")
    ended.open()
}

private func writeStdin(pipeline: ProcessPipeline, byte: Byte): Unit {
    let written = pipeline.stdin.direct.writer.getOrThrow().write(ByteView([byte]), options: IOOptions())
    require(written == 1, "the still-live original child refused its stdin byte")
}

private func releaseOutputs(pipeline: ProcessPipeline, ends: Array<Int32>, lane: String): Unit {
    spawnScoped { pipeline.closeStreams() }.await()
    require(unsafe { ol_test_exit_window_fd_open(ends[1]) } == 0 && unsafe { ol_test_exit_window_fd_open(ends[2]) } == 0,
        "${lane}: the two output lanes were not released")
}

private func laneReader(pipeline: ProcessPipeline, lane: String): DirectReader {
    if (lane == "stdout") { pipeline.stdout.direct.reader.getOrThrow() } else {
        pipeline.stderr.direct.reader.getOrThrow()
    }
}

private func laneField(ends: Array<Int32>, lane: String): Int32 {
    if (lane == "stdout") { ends[1] } else { ends[2] }
}

/*
 * `exit-held`: the held lane's end differs from both the exit and the other
 * lane's EOF. Everything runs inside one task scope because Direct stream
 * operations require a scope owner.
 */
private func exitHeldWindow(helper: String, control: String, lane: String): Unit {
    spawnScoped {
        let gate = openWindowGate(control)
        clearWindowMarks(gate)
        armProcessQualification()
        require(unsafe { ol_test_exit_window_arm_any() } == 0, "${lane}: could not arm the exit gate")
        var parked = true
        let engine = LinuxProcessEngine(maxChildren: 1)
        let ended = Latch()
        var pending: Option<ScopeTask<Unit>> = None
        try {
            let pipeline = engine.startPipeline([windowCommand(helper, ["exit-held", control, lane, control])])
            let child = pipeline.child(0)
            let ends = processObservedDescriptors()
            require(ends.size == 3 && ends[0] > 2 && ends[1] > 2 && ends[2] > 2,
                "${lane}: the pipeline did not adopt three distinct ends")
            let target = laneReader(pipeline, lane)
            let other = laneReader(pipeline, if (lane == "stdout") { "stderr" } else { "stdout" })
            let targetFd = laneField(ends, lane)
            readMarker(target, lane)
            pending = Some(spawnScoped { awaitLaneEnd(target, ended) })
            require(unsafe { ol_test_stream_wait_read_eagain(targetFd, 5000) } == 1,
                "${lane}: the held lane never reached a real kernel EAGAIN")
            require(!ended.isOpen(), "${lane}: the held lane ended before its descendant was released")
            writeStdin(pipeline, 0x47) /* 'G' */
            require(unsafe { ol_test_exit_window_held(5000) } == 1, "${lane}: waitid did not seal the exit")
            windowExit(child.waitExit(), HoldExit, lane)
            require(!child.isReaped() && unsafe { ol_test_exit_window_reaps() } == 0,
                "${lane}: observing the exit consumed the original PID")
            require(!ended.isOpen(), "${lane}: the held lane ended together with the original exit")
            readExactEnd(other, ByteView.empty, lane)
            require(unsafe { flock(gate, 8) } == 0, "${lane}: could not release the fixture descendant")
            pending.getOrThrow().await()
            pending = None
            require(ended.isOpen(), "${lane}: the held lane did not end when its descendant released it")
            releaseOutputs(pipeline, ends, lane)
            require(unsafe { ol_test_exit_window_release() } == 0, "${lane}: could not release the reap")
            parked = false
            child.waitReaped()
            require(child.isReaped() && unsafe { ol_test_exit_window_reaps() } == 1,
                "${lane}: the original PID was not consumed exactly once")
            windowExit(child.waitExit(), HoldExit, lane)
            println("[process] exit-window lane=${lane} target=H other-eof=0 pending=1 exit=Exited(5) " +
                "gate=held reaped-before=0 target-eof=0 extra=0 reaps=1")
        } finally {
            if (parked) { unsafe { ol_test_exit_window_release(); () } }
            unsafe { flock(gate, 8) }
            if (let Some(task) <- pending) {
                try { task.await() } catch (_: Exception) { () } catch (_: Error) { () }
            }
            unsafe { close(gate) }
            try { engine.shutdown() } catch (_: Exception) { () }
        }
    }.await()
}

/*
 * `hold`: the other lane is a real EOF while the PID lives, then the held lane
 * ends on 'R', and only 'Q' ends the child. Both ends precede the exit, which
 * precedes the reaping `waitpid`.
 */
private func holdWindow(helper: String, control: String, lane: String): Unit {
    spawnScoped {
        let gate = openWindowGate(control)
        clearWindowMarks(gate)
        armProcessQualification()
        require(unsafe { ol_test_exit_window_arm_any() } == 0, "${lane}: could not arm the exit gate")
        var parked = true
        let engine = LinuxProcessEngine(maxChildren: 1)
        let ended = Latch()
        var pending: Option<ScopeTask<Unit>> = None
        try {
            let pipeline = engine.startPipeline([windowCommand(helper, ["hold", control, lane, control])])
            let child = pipeline.child(0)
            let ends = processObservedDescriptors()
            require(ends.size == 3 && ends[0] > 2 && ends[1] > 2 && ends[2] > 2,
                "${lane}: the pipeline did not adopt three distinct ends")
            let target = laneReader(pipeline, lane)
            let other = laneReader(pipeline, if (lane == "stdout") { "stderr" } else { "stdout" })
            let targetFd = laneField(ends, lane)
            readMarker(target, lane)
            pending = Some(spawnScoped { awaitLaneEnd(target, ended) })
            require(unsafe { ol_test_stream_wait_read_eagain(targetFd, 5000) } == 1,
                "${lane}: the held lane never reached a real kernel EAGAIN")
            /* The other lane's EOF is the direct child's own copies closing. */
            readExactEnd(other, ByteView.empty, lane)
            require(!ended.isOpen() && !child.isReaped(), "${lane}: the lane ended before the PID did")
            require(unsafe { flock(gate, 8) } == 0, "${lane}: could not release the fixture gate")
            writeStdin(pipeline, 0x52) /* 'R' */
            pending.getOrThrow().await()
            pending = None
            require(ended.isOpen(), "${lane}: 'R' did not release the held lane")
            require(!child.isReaped(), "${lane}: the held lane ended the PID instead of stdin")
            /* A live child still reads stdin: a dead one would make this EPIPE. */
            writeStdin(pipeline, 0x51) /* 'Q' */
            require(unsafe { ol_test_exit_window_held(5000) } == 1, "${lane}: waitid did not seal the exit")
            windowExit(child.waitExit(), FullHoldExit, lane)
            require(!child.isReaped() && unsafe { ol_test_exit_window_reaps() } == 0,
                "${lane}: observing the exit consumed the original PID")
            /* Every fixture write of this round has happened by now. */
            windowMark(gate, 10, 0x4c, lane) /* 'L' own copies closed */
            windowMark(gate, 11, 0x45, lane) /* 'E' descendant released, child alive */
            releaseOutputs(pipeline, ends, lane)
            require(unsafe { ol_test_exit_window_release() } == 0, "${lane}: could not release the reap")
            parked = false
            child.waitReaped()
            require(child.isReaped() && unsafe { ol_test_exit_window_reaps() } == 1,
                "${lane}: the original PID was not consumed exactly once")
            windowExit(child.waitExit(), FullHoldExit, lane)
            println("[process] exit-window hold lane=${lane} target=H other-eof=0 pending-before-R=1 " +
                "alive-after-R=1 target-eof=0 extra=0 exit=Exited(7) gate=held reaps=1")
        } finally {
            if (parked) { unsafe { ol_test_exit_window_release(); () } }
            unsafe { flock(gate, 8) }
            if (let Some(task) <- pending) {
                try { task.await() } catch (_: Exception) { () } catch (_: Error) { () }
            }
            unsafe { close(gate) }
            try { engine.shutdown() } catch (_: Exception) { () }
        }
    }.await()
}

/*
 * `both-eof`: both lanes are real EOF while the PID lives and only its own
 * stdin can end it. Both 'R' and 'Q' are accepted by the live child, then the
 * exit and the separate reap follow.
 */
private func bothEofWindow(helper: String, control: String): Unit {
    spawnScoped {
        let gate = openWindowGate(control)
        clearWindowMarks(gate)
        armProcessQualification()
        require(unsafe { ol_test_exit_window_arm_any() } == 0, "both: could not arm the exit gate")
        var parked = true
        let engine = LinuxProcessEngine(maxChildren: 1)
        try {
            let pipeline = engine.startPipeline([windowCommand(helper, ["both-eof", control, control])])
            let child = pipeline.child(0)
            let ends = processObservedDescriptors()
            require(ends.size == 3 && ends[0] > 2 && ends[1] > 2 && ends[2] > 2,
                "both: the pipeline did not adopt three distinct ends")
            readExactEnd(pipeline.stdout.direct.reader.getOrThrow(), ByteView([WindowMarker]), "stdout")
            readExactEnd(pipeline.stderr.direct.reader.getOrThrow(), ByteView([WindowMarker]), "stderr")
            require(!child.isReaped(), "both: both lanes ended the original PID")
            require(unsafe { flock(gate, 8) } == 0, "both: could not release the fixture gate")
            writeStdin(pipeline, 0x52) /* 'R' */
            writeStdin(pipeline, 0x51) /* 'Q' */
            require(unsafe { ol_test_exit_window_held(5000) } == 1, "both: waitid did not seal the exit")
            windowExit(child.waitExit(), FullHoldExit, "both")
            require(!child.isReaped() && unsafe { ol_test_exit_window_reaps() } == 0,
                "both: observing the exit consumed the original PID")
            windowMark(gate, 10, 0x4c, "both")
            windowMark(gate, 11, 0x45, "both")
            releaseOutputs(pipeline, ends, "both")
            require(unsafe { ol_test_exit_window_release() } == 0, "both: could not release the reap")
            parked = false
            child.waitReaped()
            require(child.isReaped() && unsafe { ol_test_exit_window_reaps() } == 1,
                "both: the original PID was not consumed exactly once")
            windowExit(child.waitExit(), FullHoldExit, "both")
            println("[process] exit-window both-eof stdout=H stderr=H both-eof=1 stdin=R,Q exit=Exited(7) " +
                "gate=held reaps=1")
        } finally {
            if (parked) { unsafe { ol_test_exit_window_release(); () } }
            unsafe { flock(gate, 8) }
            unsafe { close(gate) }
            try { engine.shutdown() } catch (_: Exception) { () }
        }
    }.await()
}

func processExitWindows(helper: String, control: String): Unit {
    exitHeldWindow(helper, control, "stdout")
    exitHeldWindow(helper, control, "stderr")
    holdWindow(helper, control, "stdout")
    holdWindow(helper, control, "stderr")
    bothEofWindow(helper, control)
}
