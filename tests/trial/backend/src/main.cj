package trial_backend

import oros.cli.{Command, UsageError, parse, usage}
import oros.concurrent.spawnScoped
import oros.io.{EngineLimits, IOException, IOErrorKind, readToEndDirect}
import oros.io.Reader
import oros_linux.{LinuxEngine, LinuxFileBackend}
import oros.fs.{OpenMode, openWith}
import oros.path.Path
import std.collection.ArrayList
import std.fs.Directory
import trialcore.*

/*
 * Backend lane: the same audit, but every retained file is read through the
 * explicitly selected Linux provider (`oros_linux`) linked from the extracted
 * archive. Directory enumeration stays with std.fs because `oros.fs` declares
 * that it does not enumerate; that boundary is a reported friction point, not
 * a gap worked around by reimplementing it.
 */

class LinuxSource <: TextSource {
    let engine: LinuxEngine

    init(engine: LinuxEngine) { this.engine = engine }

    public func readText(path: String, maxBytes: Int64): String {
        let file = try {
            /* The shipping backend opens existing files read-write; never write. */
            openWith(Some(LinuxFileBackend(engine)), Path(path), OpenMode.ReadWrite).views
        } catch (error: IOException) {
            ioFailure("cannot open ${path}: ${fileFailure(error)}")
        }
        try {
            let bytes = try {
                spawnScoped { readToEndDirect(file.direct, maxBytes) }.await()
            } catch (error: IOException) {
                ioFailure("cannot read ${path}: ${fileFailure(error)}")
            }
            String.fromUtf8(bytes)
        } finally {
            spawnScoped { file.direct.close() }.await()
        }
    }

    /* `DirectSized.length()` is the provider's own size query: one operation. */
    public func length(path: String): Int64 {
        let file = try {
            openWith(Some(LinuxFileBackend(engine)), Path(path), OpenMode.ReadWrite).views
        } catch (error: IOException) {
            ioFailure("cannot open ${path}: ${fileFailure(error)}")
        }
        try {
            spawnScoped { file.direct.length() }.await()
        } catch (error: IOException) {
            ioFailure("cannot stat ${path}: ${fileFailure(error)}")
        } finally {
            spawnScoped { file.direct.close() }.await()
        }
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

func fileFailure(error: IOException): String {
    "status=${error.kind} transferred=${error.transferred} native=${error.nativeStatus} ${error.message}"
}

main(args: Array<String>): Int64 {
    let command = Command("trial-backend", help: "Reconcile retained Oros release data through the Linux file provider")
    command.option("release", required: true, help: "release directory with receipt.json and the same-source tables")
    command.option("bundle", required: true, help: "retained obligation bundle")
    command.option("extract", required: true, help: "extracted archive root")
    command.option("archive", required: true, help: "the delivered tar file the extract came from")
    let matched = try {
        parse(command, args)
    } catch (error: UsageError) {
        eprintln("trial-backend: ${error.message}")
        eprintln(usage("trial-backend", command))
        return ExitUsage
    }
    let inputs = TrialInputs(matched.text("release").getOrThrow(), matched.text("bundle").getOrThrow(),
        matched.text("extract").getOrThrow(), matched.text("archive").getOrThrow())
    let engine = try {
        LinuxEngine(EngineLimits(16384, 2, 2), 8192, 16384)
    } catch (error: Exception) {
        eprintln("trial-backend: cannot start the Linux engine: ${error.message}")
        return ExitIO
    }
    let facts = FactList()
    let status = try {
        auditAll(LinuxSource(engine), inputs, facts)
        0
    } catch (error: TrialError) {
        eprintln("trial-backend: ${error.message}")
        error.status
    } catch (error: Exception) {
        eprintln("trial-backend: unexpected failure: ${error.message}")
        ExitData
    }
    let shutdown = try {
        engine.shutdown()
        true
    } catch (error: Exception) {
        eprintln("trial-backend: engine shutdown failed: ${error.message}")
        false
    }
    if (!shutdown) { return ExitIO }
    if (status != 0) { return status }
    facts.print()
    println("trial-backend: PASS")
    0
}
