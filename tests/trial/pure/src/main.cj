package trial_pure

import oros.cli.{Command, UsageError, parse, usage}
import std.collection.ArrayList
import std.fs.{Directory, File, OpenMode}
import trialcore.*

/*
 * Pure lane: no provider is selected and no native archive is linked. Files
 * enter through `std.fs`; `oros.cli`, `oros.csv`, `oros.json` and
 * `oros.serialization` decide what the retained data means.
 */

class StdSource <: TextSource {
    public func readText(path: String, maxBytes: Int64): String {
        let file = try {
            File(path, OpenMode.Read)
        } catch (error: Exception) {
            ioFailure("cannot open ${path}: ${error.message}")
        }
        try {
            let length = file.length
            if (length > maxBytes) { dataFailure("${path}: ${length} bytes exceeds the ${maxBytes}-byte limit") }
            let bytes = Array<Byte>(length, repeat: 0)
            var done: Int64 = 0
            while (done < length) {
                let count = file.read(bytes[done..length])
                if (count == 0) { ioFailure("${path}: ended after ${done} of ${length} bytes") }
                done += count
            }
            String.fromUtf8(bytes)
        } finally {
            file.close()
        }
    }

    public func length(path: String): Int64 {
        let file = try {
            File(path, OpenMode.Read)
        } catch (error: Exception) {
            ioFailure("cannot stat ${path}: ${error.message}")
        }
        try { file.length } finally { file.close() }
    }

    public func list(path: String): Array<String> {
        let entries = try {
            Directory.readFrom(path)
        } catch (error: Exception) {
            ioFailure("cannot list ${path}: ${error.message}")
        }
        let names = ArrayList<String>()
        for (entry in entries) { names.add(entry.name) }
        names.toArray()
    }
}

main(args: Array<String>): Int64 {
    let command = Command("trial-pure", help: "Reconcile retained Oros release data through the pure library")
    command.option("release", required: true, help: "release directory with receipt.json and the same-source tables")
    command.option("bundle", required: true, help: "retained obligation bundle")
    command.option("extract", required: true, help: "extracted archive root")
    command.option("archive", required: true, help: "the delivered tar file the extract came from")
    let matched = try {
        parse(command, args)
    } catch (error: UsageError) {
        eprintln("trial-pure: ${error.message}")
        eprintln(usage("trial-pure", command))
        return ExitUsage
    }
    let inputs = TrialInputs(matched.text("release").getOrThrow(), matched.text("bundle").getOrThrow(),
        matched.text("extract").getOrThrow(), matched.text("archive").getOrThrow())
    let facts = FactList()
    try {
        auditAll(StdSource(), inputs, facts)
    } catch (error: TrialError) {
        eprintln("trial-pure: ${error.message}")
        return error.status
    } catch (error: Exception) {
        eprintln("trial-pure: unexpected failure: ${error.message}")
        return ExitData
    }
    facts.print()
    println("trial-pure: PASS")
    0
}
