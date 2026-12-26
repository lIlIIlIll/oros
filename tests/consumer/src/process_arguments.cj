package oros_consumer

import oros.bytes.{ByteView, compare}
import oros.env.{Args, Environment}
import oros.path.Path
import oros.process.{ProcessCaptureLimits, ProcessCommand, ProcessExit, ProcessLaunchError}
import oros_linux.{LinuxProcessEngine, afterProcessStageSnapshot}

foreign {
    func ol_test_proc_pipe_calls(): Int64
    func ol_test_proc_spawn_calls(): Int64
}

private func rejectedBeforeLaunch(field: String, action: () -> Unit): Unit {
    let pipes = unsafe { ol_test_proc_pipe_calls() }
    let spawns = unsafe { ol_test_proc_spawn_calls() }
    try { action() } catch (_: IllegalArgumentException) {
        require(unsafe { ol_test_proc_pipe_calls() } == pipes && unsafe { ol_test_proc_spawn_calls() } == spawns,
            "invalid ${field} reached pipe2 or posix_spawn")
        println("[process] invalid=${field} pipe2=0 spawn=0")
        return
    }
    throw IllegalStateException("Process accepted invalid ${field}")
}

private func verifyFrame(prefix: ByteView, offset: Int64, text: String): Int64 {
    require(offset < prefix.size && Int64(prefix[offset]) == text.size, "wrong child argument frame length")
    require(compare(prefix.slice(offset + 1, text.size), ByteView(text)) == EQ, "child received different bytes")
    offset + text.size + 1
}

func processArgumentBoundaries(helper: String): Unit {
    let engine = LinuxProcessEngine(maxChildren: 2)
    try {
        let caps = ProcessCaptureLimits(512, 0, 512)
        let launch = { path: String, zero: String, args: Array<String>, env: Environment =>
            let cmd = ProcessCommand(Path(path), Args(zero, args), environment: env)
            engine.capturePipeline([cmd], ByteView.empty, caps).waitResult()
            ()
        }
        let empty = Environment.empty()
        rejectedBeforeLaunch("manual-empty", { => engine.startPipeline([]); () })
        rejectedBeforeLaunch("capture-empty", { => engine.capturePipeline([], ByteView.empty, caps); () })
        rejectedBeforeLaunch("relative", { => launch("cat", "cat", [], empty) })
        rejectedBeforeLaunch("empty-argv0", { => launch(helper, "", [], empty) })
        rejectedBeforeLaunch("nul-path", { => launch("${helper}\u{0}tail", "zero", [], empty) })
        rejectedBeforeLaunch("nul-argv0", { => launch(helper, "a\u{0}b", [], empty) })
        for (i in 0..3) {
            let values = ["a", "b", "c"]
            values[i] = "x\u{0}y"
            rejectedBeforeLaunch("nul-arg${i + 1}", { => launch(helper, "zero", values, empty) })
        }
        rejectedBeforeLaunch("empty-env-name", { => launch(helper, "zero", [], empty.extended("", "v")) })
        rejectedBeforeLaunch("equals-env-name", { => launch(helper, "zero", [], empty.extended("a=b", "v")) })
        rejectedBeforeLaunch("nul-env-name", { => launch(helper, "zero", [], empty.extended("a\u{0}b", "v")) })
        rejectedBeforeLaunch("nul-env-value", { => launch(helper, "zero", [], empty.extended("A", "a\u{0}b")) })
        for (explicit in [false, true]) {
            let zero = "零号"
            let literal = "空 格;$HOME*'"
            let inputs = ["argument-frames", "", literal]
            let path = Path(helper)
            let args = Args(zero, inputs)
            let command = if (explicit) {
                ProcessCommand(path, args, environment: empty.extended("EMPTY_ENTRY", "").extended("LITERAL_ENTRY", "值=二"))
            } else {
                ProcessCommand(path, args)
            }
            let stages = [command]
            inputs[2] = "source mutated"
            let replacement = ProcessCommand(Path("/bin/false"), Args("false", []))
            afterProcessStageSnapshot({ => stages[0] = replacement })
            let capture = engine.capturePipeline(stages, ByteView.empty, caps).waitResult()
            require(refEq(stages[0], replacement), "test did not replace the original stage before submission")
            match (capture.stage(0).requireExit()) {
                case Exited(code) => require(code == 127, "real exit 127 was replaced or wrong stage launched")
                case Signalled(_) => throw IllegalStateException("expected a normal child exit")
            }
            let out = capture.streams.stdout
            var offset: Int64 = 0
            for (text in [zero, "argument-frames", "", literal]) { offset = verifyFrame(out.prefix, offset, text) }
            require(offset < out.prefix.size && out.prefix[offset] == (if (explicit) { 2u8 } else { 0u8 }), "wrong env count")
            offset++
            if (explicit) { offset = verifyFrame(out.prefix, offset, ""); offset = verifyFrame(out.prefix, offset, "值=二") }
            require(!out.overflow && out.failure.isNone() && offset == out.observedBytes && offset == out.prefix.size,
                "unaccounted literal frame data")
            println("[process] literal-frames explicit=${explicit} argv=4 stage-snapshot=true exit=127")
        }
        var missing = false
        try { engine.startPipeline([ProcessCommand(Path("${helper}.missing"), Args("missing", []))]) }
        catch (e: ProcessLaunchError) { require(e.stage == 0 && e.nativeStatus == 2, "lost original ENOENT"); missing = true }
        require(missing, "missing stage produced a pipeline")
        println("[process] missing-stage=0 errno=2")
    } finally { engine.shutdown() }
}
