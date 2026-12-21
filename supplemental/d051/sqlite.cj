import oros.db.{Database, DbException, DbFailure, DbValue}
import oros.path.Path
import oros_linux_sqlite.{SqliteDriver, SqliteLimits}

private func check(ok: Bool, label: String): Unit {
    if (!ok) { throw IllegalStateException(label) }
}

private func reject(reason: DbFailure, status: Int32, operation: () -> Unit): Unit {
    try { operation() } catch (error: DbException) {
        check(error.reason == reason, "Expected ${reason}, got ${error.reason}")
        check(error.nativeStatus == status, "Expected ${status}, got ${error.nativeStatus}")
        return
    }
    throw IllegalStateException("Expected ${reason}")
}

private func budget(path: Path): Unit {
    let driver = SqliteDriver(path, limits: SqliteLimits(maxSqlBytes: 8, maxRows: 1,
        maxParameterBytes: 8, maxRowBytes: 8))
    let raw = driver.open()
    try {
        let visit = { row: Array<DbValue> =>
            if (let DbValue.Integer(i) <- row[0]) { check(i == 9, "Integer binding") }
            else { throw IllegalStateException("Expected integer") }
            true
        }
        check(raw.query("SELECT ?", [DbValue.Integer(9)], visit) == 1, "Exact limits")
        reject(DbFailure.LimitExceeded, 0, { => let _ = raw.query("SELECT ? ", [DbValue.Integer(9)], visit) })
        reject(DbFailure.InvalidParameter, 0, { => let _ = raw.query("SELECT ?", [], visit) })
    } finally { raw.close() }
    let writer = SqliteDriver(path, limits: SqliteLimits(maxParameterBytes: 3)).open()
    try {
        writer.execute("CREATE TABLE payload(a,b)", [])
        let sql = "INSERT INTO payload VALUES(?,?)"
        writer.execute(sql, [DbValue.Text("ab"), DbValue.Blob([0])])
        reject(DbFailure.LimitExceeded, 0, { => writer.execute(sql, [DbValue.Text("ab"), DbValue.Blob([0, 1])]) })
        check(writer.query("SELECT a,b FROM payload", [], { _ => true }) == 1, "Excess bind was written")
    } finally { writer.close() }
    let empty = SqliteDriver(path, limits: SqliteLimits(maxParameterBytes: 0, maxRowBytes: 0)).open()
    try {
        let count = empty.query("SELECT ?, ?, ?", [DbValue.Null, DbValue.Text(""), DbValue.Blob([])], { row =>
            match ((row[0], row[1], row[2])) {
                case (Null, Text(text), Blob(blob)) => check(text.isEmpty() && blob.isEmpty(), "Empty values")
                case _ => throw IllegalStateException("Lost empty value type")
            }
            true
        })
        check(count == 1, "Zero payload")
    } finally { empty.close() }
    println("PASS SQLite exact SQL/row/parameter limits, plus one and empty values")
}

private func isolation(path: Path): Unit {
    let db = Database(SqliteDriver(path), 1)
    try {
        db.withSession<Unit>({ s => s.execute("CREATE TABLE records(id INTEGER PRIMARY KEY)") })
        reject(DbFailure.Constraint, 1555, { =>
            db.withSession<Unit>({ s =>
                s.execute("INSERT INTO records VALUES(7)")
                s.execute("INSERT INTO records VALUES(7)")
            })
        })
        reject(DbFailure.Constraint, 1555, { =>
            db.transaction<Unit>({ s =>
                s.execute("INSERT INTO records VALUES(8)")
                s.execute("INSERT OR ROLLBACK INTO records VALUES(7)")
            })
        })
        for (sql in ["ATTACH ':memory:' AS tmp", "DETACH tmp", "PRAGMA user_version=1",
            "CREATE TEMP TABLE records(id)", "CREATE VIRTUAL TABLE v USING fts5(body)"]) {
            reject(DbFailure.InvalidStatement, 23, { => db.withSession<Unit>({ s => s.execute(sql) }) })
        }
    } finally { db.close(); db.awaitDrained() }
    let reader = SqliteDriver(path, readOnly: true).open()
    try {
        let n = reader.query("SELECT id FROM records", [], { row =>
            if (let DbValue.Integer(i) <- row[0]) { check(i == 7, "Autocommit or rollback lost") }
            else { throw IllegalStateException("Invalid persisted value") }
            true
        })
        check(n == 1, "Wrong persisted count")
    } finally { reader.close() }
    println("PASS SQLite autocommit survives, implicit rollback, authorization=23 primary-key=1555 and reopen")
}

main(args: Array<String>) {
    let path = Path(args[0])
    if (args.size == 1) {
        budget(path)
        isolation(path)
    } else {
        let reader = SqliteDriver(path, readOnly: true).open()
        try {
            check(reader.query("SELECT id FROM records", [], { _ => true }) == 1, "Read-only control")
        } finally { reader.close() }
        reject(DbFailure.Native, 8, { => SqliteDriver(path).open().close() })
        reject(DbFailure.Native, 1550, { => SqliteDriver(Path(args[1])).open().close() })
        println("PASS SQLite read-only readable, downgrade=8 symlink=1550")
    }
}
