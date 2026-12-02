package oros_process_tool

import oros.bytes.ByteView
import oros.concurrent.spawnScoped

main(argv: Array<String>): Int64 {
    let cli = try { parseCli(argv) }
    catch (error: IllegalArgumentException) {
        eprintln("argv: ${error.message}")
        return 2
    }
    try {
        spawnScoped { run(cli) }.await()
    } catch (error: Exception) {
        reportException("runtime", error)
        3
    } catch (error: Error) {
        eprintln("runtime: ${error.message}")
        3
    }
}

private func run(cli: Cli): Int64 {
    let (file, cleanupFailed) = loadFile(cli.file, cli.fileMax)
    if (let Some(bytes) <- file) {
        say("input bytes=${bytes.size}")
        if (cleanupFailed) { return 3 }
        if (let Some(text) <- extractText(bytes, cli.jsonDepth)) {
            let reserved = cli.limits.totalBytes + 2 * ProcessChunkBytes
            if (text.size > Int64.Max - reserved) {
                eprintln("argv: capture limits leave no room for the decoded input")
                return 2
            }
            return runPipeline(cli, ByteView(text), reserved + text.size)
        }
    }
    if (cleanupFailed) { 3 } else { 2 }
}
