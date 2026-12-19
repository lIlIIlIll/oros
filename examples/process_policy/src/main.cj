package oros_process_policy_example

import oros.env.{Args, Environment}
import oros.io.{IOException, IOErrorKind}
import oros.path.Path
import oros.process.{ProcessCaptureLimits, ProcessCommand, ToolLimits}

main(): Int64 {
    let arguments = ["a; literal", ""]
    let env = Environment.empty().extended("EXAMPLE", "42")
    let command = ProcessCommand(Path("/bin/cat"), Args("literal zero", arguments), environment: env)
    arguments[0] = "changed"
    if (command.argumentCount != 2 || command.argumentZero != "literal zero" ||
        command.argument(0) != "a; literal" || command.argument(1) != "" ||
        command.environment.get("EXAMPLE").getOrThrow() != "42" || command.environment.contains("PATH")) { return 1 }
    var refused = 0
    try { ProcessCommand(Path("cat"), Args("cat", [])) } catch (_: IllegalArgumentException) { refused++ }
    try { ProcessCommand(Path("/bin/cat"), Args("", [])) } catch (_: IllegalArgumentException) { refused++ }
    try { ProcessCommand(Path("/bin/cat"), Args("cat", ["a\u{0}b"])) }
    catch (_: IllegalArgumentException) { refused++ }
    try { ProcessCommand(Path("/bin/cat"), Args("cat", []), environment: env.extended("bad=name", "x")) }
    catch (_: IllegalArgumentException) { refused++ }
    try { ProcessCaptureLimits(-1, 0, 0) } catch (_: IllegalArgumentException) { refused++ }
    try { ProcessCaptureLimits(Int64.Max, 1, Int64.Max) }
    catch (e: IOException) { if (e.kind == IOErrorKind.LimitExceeded && e.transferred == 0) { refused++ } }
    let caps = ProcessCaptureLimits(3, 5, 8)
    if (refused != 6 || caps.stdoutBytes != 3 || caps.stderrBytes != 5 || caps.totalBytes != 8) { return 1 }
    let tool = ToolLimits(caps, 5, 8)
    if (tool.stdoutLimit != 5 || tool.combinedLimit != 8 || tool.retain.stderrBytes != 5) { return 1 }
    try { ToolLimits(caps, 2, 8); return 1 } catch (_: IllegalArgumentException) { () }
    println("PASS process-policy")
    return 0
}