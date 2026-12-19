package oros_process_example

import oros.bytes.{ByteView, compare}
import oros.concurrent.spawnScoped
import oros.env.{Args, Environment}
import oros.io.IOOptions
import oros.time.SystemClock
import oros.path.Path
import oros.process.{ProcessCaptureLimits, ProcessCommand, ProcessExit, ToolEnd, ToolLimits, ToolProgram}
import oros_linux.LinuxProcessEngine

main(): Int64 {
    let clock = SystemClock()
    let engine = LinuxProcessEngine(maxChildren: 2, clock: clock)
    try {
        let result = engine.capturePipeline([
            ProcessCommand(Path("/bin/tee"), Args("tee", ["/dev/stderr"])),
            ProcessCommand(Path("/bin/cat"), Args("cat", []))
        ], ByteView("abc"), ProcessCaptureLimits(3, 2, 5)).waitResult()
        if (result.childCount != 2 || result.streams.stdinBytes != 3 || result.streams.stdinFailure.isSome() ||
            compare(result.streams.stdout.prefix, ByteView("abc")) != EQ || result.streams.stdout.observedBytes != 3 ||
            result.streams.stdout.overflow || result.streams.stdout.failure.isSome() ||
            compare(result.streams.stderr.prefix, ByteView("ab")) != EQ || result.streams.stderr.observedBytes != 3 ||
            !result.streams.stderr.overflow || result.streams.stderr.failure.isSome()) { return 1 }
        for (i in 0..2) {
            if (let ProcessExit.Exited(code) <- result.stage(i).requireExit()) {
                if (code != 0) { return 1 }
            } else { return 1 }
        }
        let tool = spawnScoped {
            engine.runTool(ToolProgram.Absolute(Args("/bin/cat", [])), Environment.empty(), ByteView("abc"),
                ToolLimits(ProcessCaptureLimits(3, 0, 3), 3, 3), options: IOOptions().withTimeout(5 * Duration.second, clock))
        }.await()
        match ((tool.end, tool.capture.stage(0).requireExit())) {
            case (ToolEnd.Finished, ProcessExit.Exited(0)) => ()
            case _ => return 1
        }
        if (tool.controlError.isSome() || tool.capture.streams.stdinBytes != 3 ||
            compare(tool.capture.streams.stdout.prefix, ByteView("abc")) != EQ) { return 1 }
        println("PASS supervised-tool")
    } finally { engine.shutdown() }
    println("PASS linux-process")
    return 0
}