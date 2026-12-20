package oros_archive_index

import oros.archive.{ArchiveEntry, ArchiveLimits, readTar}
import oros.bytes.ByteView
import oros.db.{Database, DbException, DbSession, DbValue}
import oros.io.readStreamToEnd
import oros.numeric.{Rational, describeIntegers}
import oros.os.{LockMode, OsException}
import oros.path.Path
import oros.regex.{CompiledRegex, RegexException, RegexLimits}
import oros_linux_os.LinuxFileSystem
import oros_linux_pcre2.Pcre2Engine
import oros_linux_sqlite.{SqliteDriver, SqliteLimits}
import std.collection.ArrayList
import std.fs.{File, OpenMode}
import std.math.numeric.BigInt

private const MaxEntries: Int64 = 4096
private const ArchiveBytes: Int64 = 16 * 1024 * 1024

private func load(path: String): Array<ArchiveEntry> {
    let input = File(path, OpenMode.Read)
    let bytes = withRelease<Array<Byte>>({ => input.close() }, { =>
        readStreamToEnd(input, maxBytes: ArchiveBytes)
    })
    readTar(ByteView(bytes), ArchiveLimits(MaxEntries, ArchiveBytes, ArchiveBytes))
}

private func replaceIndex(session: DbSession, entries: Array<ArchiveEntry>, rule: CompiledRegex): Unit {
    session.execute("CREATE TABLE IF NOT EXISTS files(name TEXT PRIMARY KEY, bytes INTEGER NOT NULL)")
    session.execute("CREATE TABLE IF NOT EXISTS inventory(total INTEGER NOT NULL)")
    session.execute("DELETE FROM files")
    session.execute("DELETE FROM inventory")
    session.execute("INSERT INTO inventory VALUES(?)", parameters: [DbValue.Integer(entries.size)])
    for (entry in entries) {
        let name = entry.path.toString()
        if (rule.fullMatch(name).isSome()) {
            session.execute("INSERT INTO files(name,bytes) VALUES(?,?)",
                parameters: [DbValue.Text(name), DbValue.Integer(entry.content.size)])
        }
    }
}

private func column(row: Array<DbValue>): Int64 {
    if (let DbValue.Integer(n) <- row[0] && n >= 0) { return n }
    throw IllegalArgumentException("Expected a nonnegative index value")
}

private func report(session: DbSession): String {
    let totals = ArrayList<Int64>()
    session.query("SELECT total FROM inventory LIMIT 2", { row => totals.add(column(row)); true })
    if (totals.size != 1 || totals[0] > MaxEntries) { throw IllegalArgumentException("Invalid index total") }
    let sizes = ArrayList<Int64>()
    session.query("SELECT bytes FROM files", { row => sizes.add(column(row)); true })
    if (sizes.size > totals[0]) { throw IllegalArgumentException("Invalid match count") }
    let ratio = if (totals[0] == 0) { "none" } else { Rational(BigInt(sizes.size), BigInt(totals[0])).toString() }
    let counts = "matched=${sizes.size} total=${totals[0]} ratio=${ratio}"
    if (let Some(stats) <- describeIntegers(sizes.toArray())) {
        return counts + " min=${stats.minimum} max=${stats.maximum} mean=${stats.mean} median=${stats.median}"
    }
    counts
}

private func runDatabase(path: Path, args: Array<String>): String {
    let readOnly = args[0] == "report"
    let limits = SqliteLimits(maxRows: MaxEntries, maxRowBytes: 8)
    let database = Database(SqliteDriver(path, readOnly: readOnly, limits: limits), 1)
    withRelease<String>({ => database.close(); database.awaitDrained() }, { =>
        if (readOnly) { return database.transaction<String>(report) }
        let entries = load(args[2])
        let rule = Pcre2Engine().compile(args[3], limits: RegexLimits(maxInputBytes: 256))
        withRelease<String>({ => rule.close() }, { =>
            database.transaction<String>({ session =>
                replaceIndex(session, entries, rule)
                report(session)
            })
        })
    })
}

private func run(args: Array<String>): Int64 {
    let fs = LinuxFileSystem()
    if (args.size == 2 && args[0] == "space") {
        let info = fs.space(Path(args[1]))
        println("total=${info.totalBytes} free=${info.freeBytes} available=${info.availableBytes}")
        return 0
    }
    let indexing = args.size == 4 && args[0] == "index"
    if (!indexing && !(args.size == 2 && args[0] == "report")) {
        println("index ABS_DB USTAR PATTERN | report ABS_DB | space PATH")
        return 2
    }
    let path = Path(args[1])
    if (!path.isAbsolute()) { throw IllegalArgumentException("Expected absolute database path") }
    let mode = if (indexing) { LockMode.Exclusive } else { LockMode.Shared }
    if (let Some(lock) <- fs.tryLock(Path(args[1] + ".lock"), mode)) {
        let result = withRelease<String>({ => lock.close() }, { =>
            let directory = path.parent ?? throw IllegalArgumentException("Expected database filename")
            if (indexing && fs.space(directory).availableBytes == 0) {
                throw IllegalStateException("No available filesystem space")
            }
            runDatabase(path, args)
        })
        println(result)
        return 0
    }
    println("index locked")
    3
}

main(args: Array<String>): Int64 {
    try {
        run(args)
    } catch (error: DbException) {
        println("database ${error.reason} status=${error.nativeStatus}")
        4
    } catch (error: RegexException) {
        println("regex ${error.reason} status=${error.nativeStatus}")
        5
    } catch (error: OsException) {
        println("os status=${error.nativeStatus}")
        6
    } catch (error: IllegalArgumentException) {
        println(error.message)
        2
    }
}
