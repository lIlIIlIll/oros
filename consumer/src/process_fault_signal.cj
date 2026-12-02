package oros_consumer

import oros.bytes.{ByteView, compare}
import oros.concurrent.spawnScoped
import oros.env.Args
import oros.io.{DirectReader, IOException, IOErrorKind, IOOptions}
import oros.path.Path
import oros.process.{ProcessCaptureLimits, ProcessCommand, ProcessExit}
import oros_linux.{LinuxProcessEngine, LinuxStreamEngine, armProcessQualification,
    breakProcessStreamCompletionForQualification, finishProcessQualification, parkProcessWakeFailure, processObservedDescriptors,
    waitProcessAdmissionFenced, waitProcessShutdownCallers}

foreign {
    func ol_test_wait_gate_arm(pid: Int32): Int32
    func ol_test_wait_gate_held(timeoutMs: Int32): Int32
    func ol_test_wait_gate_release(): Int32
    func ol_test_wait_gate_reaps(): Int32
}

private func readSignalFrame(reader: DirectReader, size: Int64): Array<Byte> {
    let bytes = Array<Byte>(size, repeat: 0)
    var pos: Int64 = 0
    while (pos < size) {
        let count = reader.read(bytes[pos..], options: IOOptions())
        require(count > 0 && count <= size - pos, "short child sideband frame")
        pos += count
    }
    bytes
}

private func requirePipeSignal(outcome: ProcessExit): Unit {
    match (outcome) {
        case Signalled(sig) => require(sig == 13, "expected kernel SIGPIPE, not another signal")
        case Exited(code) => throw IllegalStateException("child returned from its broken-pipe write: ${code}")
    }
}

private func observeFault(engine: LinuxProcessEngine): IOException {
    try { engine.shutdown() }
    catch (e: IOException) {
        require(e.kind == IOErrorKind.Faulted && e.transferred == 0 && e.nativeStatus != 0,
            "shutdown discarded the original notification failure")
        return e
    }
    throw IllegalStateException("failed notification channel produced normal shutdown")
}

private func processFinalWakeFailure(): Unit {
    let sampled = Latch()
    let ended = Latch()
    let observed = Array<Int32>(1, repeat: 0)
    parkProcessWakeFailure({ code => observed[0] = code; sampled.open(); ended.wait() }, { => ended.open() })
    let engine = LinuxProcessEngine(maxChildren: 1)
    try {
        sampled.wait()
        let error = observeFault(engine)
        require(observed[0] == 32 && error.nativeStatus == observed[0] && refEq(error, observeFault(engine)),
            "explicit shutdown lost the unconsumed process bridge disconnect")
        println("[process] final-wake sample=empty peer=EPIPE shutdown=${error.nativeStatus} repeated=same")
    } finally {
        ended.open()
        try { engine.shutdown() } catch (_: IOException) { () }
    }
}

func processFaultSignal(helper: String): Unit {
    processFinalWakeFailure()
    // The qualifier disconnects the most recently constructed stream driver.
    // Construct the two independent owners before the driver under test.
    let outside = LinuxStreamEngine()
    let other = LinuxProcessEngine(maxChildren: 1)
    let pair = TcpStreamPair()
    var adopted = false
    try {
        let tcp = outside.adopt(pair.local, streamCapabilities(true))
        adopted = true
        let engine = LinuxProcessEngine(maxChildren: 2)
        var parked = false
        try {
            armProcessQualification()
            let cmd = { mode: String => ProcessCommand(Path(helper), Args("fixture", [mode])) }
            let signal = engine.startPipeline([cmd("write-after-close")])
            let child = signal.child(0)
            let pid = spawnScoped {
                let identity = readSignalFrame(signal.stderr.direct.reader.getOrThrow(), 4)
                let prefix = readSignalFrame(signal.stdout.direct.reader.getOrThrow(), 3)
                require(compare(ByteView(prefix), ByteView("pre")) == EQ, "wrong original child prefix")
                var value: Int32 = 0
                for (b in identity) { value = (value << 8) | Int32(b) }
                value
            }.await()
            require(pid > 0 && unsafe { ol_test_wait_gate_arm(pid) } == 0, "could not select this original child")
            parked = true
            let sibling = engine.startPipeline([cmd("wait-for-local-close")])
            let readFd = processObservedDescriptors()[1]
            let destination = Array<Byte>(1, repeat: 0x58)
            let pending = spawnScoped {
                try { sibling.stdout.direct.reader.getOrThrow().read(destination, options: IOOptions()); false }
                catch (e: IOException) {
                    (e.kind == IOErrorKind.Closed || e.kind == IOErrorKind.Faulted) && e.transferred == 0
                }
            }
            require(unsafe { ol_test_stream_wait_read_eagain(readFd, 5000) } == 1, "sibling read did not reach the kernel")
            require(breakProcessStreamCompletionForQualification() == 0 && waitProcessAdmissionFenced(),
                "a real sibling-stream wake failure did not stop admission")
            require(unsafe { ol_test_wait_gate_held(5000) } == 1, "no waitpid parked after the child's actual exit")
            requirePipeSignal(child.waitExit())
            require(!child.isReaped() && unsafe { ol_test_wait_gate_reaps() } == 0,
                "the signal report falsely acknowledged the held PID")
            let firstDone = Latch()
            let secondDone = Latch()
            let first = spawn { try { observeFault(engine) } finally { firstDone.open() } }
            let second = spawn { try { observeFault(engine) } finally { secondDone.open() } }
            require(waitProcessShutdownCallers(2), "both shutdown observers did not enter")
            require(!firstDone.isOpen() && !secondDone.isOpen(), "a shutdown observer skipped the original waitpid")
            require(pending.await() && destination[0] == 0x58, "the sibling's withdrawn read fabricated bytes or EOF")
            sibling.child(0).waitReaped()
            match (sibling.child(0).waitExit()) {
                case Exited(code) => require(code == 23, "sibling did not observe stdin EOF")
                case Signalled(_) => throw IllegalStateException("private host signalled the wrong child")
            }
            require(unsafe { ol_test_wait_gate_release() } == 0, "failed to release selected waitpid")
            parked = false
            let original = first.get()
            require(refEq(original, second.get()) && refEq(original, observeFault(engine)), "shutdown fault identity changed")
            child.waitReaped()
            require(child.isReaped() && unsafe { ol_test_wait_gate_reaps() } == 1, "selected child not consumed exactly once")
            requirePipeSignal(child.waitExit())
            let (_, reaps) = finishProcessQualification()
            require(reaps == 2, "private engine did not reap both original children")
            // Exercise both foreign owners after the faulting engine really joined.
            let result = other.capturePipeline([cmd("relay")], ByteView("ok"), ProcessCaptureLimits(2, 0, 2)).waitResult()
            match (result.stage(0).requireExit()) {
                case Exited(code) => require(code == 0, "external child changed exit")
                case Signalled(_) => throw IllegalStateException("external child was signalled")
            }
            require(compare(result.streams.stdout.prefix, ByteView("ok")) == EQ && result.streams.stdout.observedBytes == 2 &&
                result.streams.stdout.failure.isNone(), "fault escaped to external process engine")
            require(pair.peerWrite("z".toArray()) == 1, "external TCP peer failed")
            spawnScoped {
                let buf = readSignalFrame(tcp.direct.reader.getOrThrow(), 1)
                require(buf[0] == 0x7a, "fault escaped to the external TCP host")
                tcp.direct.close()
            }.await()
            println("[process] fault-signal prefix=pre signal=13 waitpid-held=2 returned=0 own-reaps=${reaps} external=tcp:z,process:ok")
        } finally {
            if (parked) { unsafe { ol_test_wait_gate_release(); () } }
            try { engine.shutdown() } catch (_: IOException) { () }
        }
    } finally {
        if (!adopted) { unsafe { close(pair.local); () } }
        pair.closePeer()
        try { other.shutdown() } finally { outside.shutdown() }
    }
}
