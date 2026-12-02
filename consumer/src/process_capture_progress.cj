package oros_consumer

import oros.bytes.{ByteView, compare}
import oros.env.Args
import oros.path.Path
import oros.process.{ProcessCaptureLimits, ProcessCommand, ProcessExit, ProcessLaneEnd}
import oros_linux.LinuxProcessEngine

private func processCode(exit: ProcessExit): Int32 {
    match (exit) {
        case Exited(value) => value
        case Signalled(sig) => throw IllegalStateException("Child received signal ${sig}")
    }
}

func processCaptureProgress(helper: String, fifo: String): Unit {
    let engine = LinuxProcessEngine(maxChildren: 3)
    try {
        let broken = ProcessCommand(Path(helper), Args("child", ["break-stdin"]))
        let input = ByteView(Array<Byte>(131072, repeat: 0x49))
        let capture = engine.capturePipeline([broken], input, ProcessCaptureLimits(2, 4, 6)).waitResult()
        let lanes = capture.streams
        let failure = lanes.stdinFailure.getOrThrow()
        match (lanes.stdinEnd) {
            case IoFailure => ()
            case _ => throw IllegalStateException("Closing the child read end must fail the input lane")
        }
        require(failure.nativeStatus == 32 && failure.transferred == 0 && lanes.stdinBytes > 0 &&
            lanes.stdinBytes < input.size && lanes.stdinReleaseFailure.isNone(), "expected actual partial input then EPIPE")
        require(compare(lanes.stdout.prefix, ByteView("ab")) == EQ && lanes.stdout.observedBytes == 3 &&
            lanes.stdout.overflow && lanes.stdout.failure.isNone() && compare(lanes.stderr.prefix, ByteView("DEFG")) == EQ &&
            lanes.stderr.observedBytes == 4 && !lanes.stderr.overflow && lanes.stderr.failure.isNone() &&
            processCode(capture.stage(0).requireExit()) == 37, "stdin EPIPE erased sibling output or exit")
        println("[process] stdin-accepted=${lanes.stdinBytes} errno=${failure.nativeStatus} failed-request=0 out=3 err=4 exit=37")

        let path = unsafe { LibC.mallocCString(fifo) }
        let gate = try { unsafe { open(path, 0x80002) } } finally { unsafe { LibC.free(path.getChars()) } }
        require(gate >= 0, "opening pressure FIFO")
        try {
            require(unsafe { ol_test_stream_read_barrier_arm_point(1) } == 0, "could not hold first data read")
            var armed = true
            try {
                let stages = Array<ProcessCommand>(3, { i =>
                    let stage = if (i == 0) { "first" } else if (i == 1) { "middle" } else { "last" }
                    ProcessCommand(Path(helper), Args("child", ["merged", stage, fifo]))
                })
                let owner = engine.capturePipeline(stages, ByteView.empty, ProcessCaptureLimits(2, 131074, 131076))
                require(unsafe { ol_test_stream_read_barrier_wait(5000) } == 1, "nothing reached the poller")
                let signal = Array<Byte>(1, repeat: 0)
                let result = unsafe {
                    let pin = acquireArrayRawData(signal)
                    try { read(gate, pin.pointer, 1) } finally { releaseArrayRawData(pin) }
                }
                require(result == 1 && signal[0] == 0x46, "no child confirmation of EAGAIN at pipe capacity")
                require(unsafe { ol_test_stream_read_barrier_resume() } == 0, "could not release original read")
                armed = false
                let merged = owner.waitResult()
                let errors = merged.streams.stderr
                require(merged.childCount == 3 && processCode(merged.stage(0).requireExit()) == 31 &&
                    processCode(merged.stage(1).requireExit()) == 42 && processCode(merged.stage(2).requireExit()) == 0,
                    "stage order or actual exit lost")
                require(compare(merged.streams.stdout.prefix, ByteView("ok")) == EQ && errors.observedBytes == 131074 &&
                    !errors.overflow && errors.failure.isNone() && errors.prefix.size == 131074 &&
                    errors.prefix[0] == 0x41 && errors.prefix[131073] == 0x5A, "lost stderr markers")
                for (i in 1..131073) { require(errors.prefix[i] == 0x4D, "lost stderr data in middle stage") }
                println("[process] merged-stderr=131074 middle=EAGAIN stdout=ok exits=31,42,0")
            } finally { if (armed) { unsafe { ol_test_stream_read_barrier_resume(); () } } }
        } finally { unsafe { close(gate); () } }
    } finally { engine.shutdown() }
}
