package oros_process_tool

import oros.env.Args
import oros.path.Path
import oros.process.{ProcessCaptureLimits, ProcessCommand}
import oros.text.parse.{ParseError, unsigned}

let ProcessChunkBytes: Int64 = 4096

struct Cli {
    let file: Path
    let fileMax: Int64
    let jsonDepth: Int64
    let limits: ProcessCaptureLimits
    let stages: Array<ProcessCommand>
    let cancelObserver: Bool

    init(file: Path, fileMax: Int64, jsonDepth: Int64, limits: ProcessCaptureLimits,
        stages: Array<ProcessCommand>, cancelObserver: Bool) {
        this.file = file
        this.fileMax = fileMax
        this.jsonDepth = jsonDepth
        this.limits = limits
        this.stages = stages
        this.cancelObserver = cancelObserver
    }
}

private func requireCount(text: String, name: String): Int64 {
    let parsed = try { unsigned(text) }
    catch (_: ParseError) { throw IllegalArgumentException("${name} must be a nonnegative decimal within Int64") }
    if (parsed.next != text.size || parsed.value > UInt64(Int64.Max)) {
        throw IllegalArgumentException("${name} must be a nonnegative decimal within Int64")
    }
    Int64(parsed.value)
}

private func requireStage(path: String, name: String, args: Array<String>): ProcessCommand {
    if (!path.startsWith("/")) { throw IllegalArgumentException("${name} must be an absolute executable path") }
    ProcessCommand(Path(path), Args(path, args))
}

func parseCli(argv: Array<String>): Cli {
    let cancel = argv.size == 9 && argv[8] == "--cancel-observer"
    if (argv.size != 8 && !cancel) {
        throw IllegalArgumentException("usage: process-tool FILE FILE_MAX JSON_DEPTH OUT_MAX ERR_MAX FILTER STAGE1 STAGE2 [--cancel-observer]")
    }
    if (argv[0].size == 0) { throw IllegalArgumentException("FILE must not be empty") }
    let fileMax = requireCount(argv[1], "FILE_MAX")
    if (fileMax == Int64.Max) { throw IllegalArgumentException("FILE_MAX leaves no room for the overflow probe") }
    let jsonDepth = requireCount(argv[2], "JSON_DEPTH")
    if (jsonDepth == 0) { throw IllegalArgumentException("JSON_DEPTH must be positive") }
    let outMax = requireCount(argv[3], "OUT_MAX")
    let errMax = requireCount(argv[4], "ERR_MAX")
    if (outMax > Int64.Max - 2 * ProcessChunkBytes - errMax) {
        throw IllegalArgumentException("OUT_MAX + ERR_MAX leaves no room for capture scratch")
    }
    let limits = ProcessCaptureLimits(outMax, errMax, outMax + errMax)
    let stages = [requireStage(argv[6], "STAGE1", ["-F", "--", argv[5]]), requireStage(argv[7], "STAGE2", [])]
    Cli(Path(argv[0]), fileMax, jsonDepth, limits, stages, cancel)
}
