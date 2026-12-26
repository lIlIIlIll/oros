package oros_linux_sqlite

import oros.concurrent.CancellationSource
import oros.db.{Database, DbException, DbFailure, DbSession, DbValue}
import oros.path.Path
import oros.pool.{PoolException, PoolFailure}
import oros.time.SystemClock
import std.collection.ArrayList
import std.env.getTempDirectory
import std.fs.{Directory, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

func withFile(body: (Path) -> Unit): Unit {
    let base = Directory.createTemp(getTempDirectory())
    try { body(Path(base.join("rows.sqlite").toString())) }
    finally { removeIfExists(base, recursive: true) }
}

func countRows(session: DbSession): Int64 {
    session.query("SELECT id FROM items", { _ => true })
}

@Test
func typedRowsRemainValidAfterAdvanceAndConnectionRelease(): Unit {
    withFile { path =>
        let db = Database(SqliteDriver(path), 1)
        let rows = ArrayList<Array<DbValue>>()
        let bytes: Array<Byte> = [0, 255, 7]
        try {
            db.transaction<Unit>({ session =>
                session.execute("CREATE TABLE items(id INTEGER PRIMARY KEY, price REAL, name TEXT, data BLOB, note)")
                session.execute("INSERT INTO items VALUES(?,?,?,?,?)", parameters: [DbValue.Integer(Int64.Min),
                    DbValue.Real(2.5), DbValue.Text("猫\u{0}'?"), DbValue.Blob(bytes), DbValue.Null])
                bytes[1] = 1
                session.execute("INSERT INTO items VALUES(?,0,?,?,NULL)", parameters: [DbValue.Integer(Int64.Max),
                    DbValue.Text(""), DbValue.Blob([])])
            })
            let n = db.withSession<Int64>({ session =>
                session.query("SELECT * FROM items ORDER BY id", { row => rows.add(row); true })
            })
            @Expect(n, 2)
        } finally {
            db.close()
            db.awaitDrained()
        }
        @Assert(rows.size, 2)
        let valid = match ((rows[0][0], rows[0][1], rows[0][2], rows[0][3], rows[0][4])) {
            case (Integer(id), Real(price), Text(name), Blob(blob), Null) =>
                id == Int64.Min && price == 2.5 && name == "猫\u{0}'?" && blob == [0u8, 255u8, 7u8]
            case _ => false
        }
        @Expect(valid)
        let empty = match ((rows[1][0], rows[1][2], rows[1][3])) {
            case (Integer(id), Text(text), Blob(blob)) => id == Int64.Max && text.isEmpty() && blob.isEmpty()
            case _ => false
        }
        @Expect(empty)
    }
}

@Test
func transactionRollbackPreservesCallerAndPreventsAccidentalCommit(): Unit {
    withFile { path =>
        let db = Database(SqliteDriver(path), 1)
        try {
            db.withSession<Unit>({ s => s.execute("CREATE TABLE items(id INTEGER PRIMARY KEY)") })
            let original = IllegalArgumentException("visitor failure")
            let caught = @AssertThrows[IllegalArgumentException](db.transaction<Int64>({ s =>
                s.execute("INSERT INTO items VALUES(1)")
                s.query("SELECT id FROM items", { _ => throw original })
            }))
            @Expect(refEq(original, caught))
            @Expect(db.withSession<Int64>(countRows), 0)
            let failure = @AssertThrows[DbException](db.transaction<Unit>({ s =>
                s.execute("INSERT INTO items VALUES(2)")
                try { s.execute("INSERT INTO items VALUES(2)") }
                catch (e: DbException) {
                    @Expect(e.reason, DbFailure.Constraint)
                    @Expect(e.nativeStatus > 0)
                }
            }))
            @Expect(failure.reason, DbFailure.Aborted)
            @Expect(db.withSession<Int64>(countRows), 0)
            db.transaction<Unit>({ s => s.execute("INSERT INTO items VALUES(3)") })
        } finally { db.close(); db.awaitDrained() }
        let reopened = Database(SqliteDriver(path, readOnly: true), 1)
        try {
            @Expect(reopened.withSession<Int64>(countRows), 1)
            let denied = @AssertThrows[DbException](reopened.withSession<Unit>({ s => s.execute("DELETE FROM items") }))
            @Expect(denied.nativeStatus & 255, 8)
            @Expect(reopened.withSession<Int64>(countRows), 1)
        } finally { reopened.close(); reopened.awaitDrained() }
    }
}

@Test
func rejectMultipleStatementsTransactionControlAndParameterMismatches(): Unit {
    withFile { path =>
        let raw = SqliteDriver(path).open()
        try {
            raw.execute("CREATE TABLE items(id)", [])
            for (sql in ["", "-- comment", "BEGIN", "COMMIT", "SAVEPOINT a", "SELECT 1",
                "INSERT INTO items VALUES(1); DELETE FROM items", "DELETE FROM items\u{0}ignored"]) {
                @Expect(@AssertThrows[DbException](raw.execute(sql, [])).reason, DbFailure.InvalidStatement)
            }
            for (sql in ["INSERT INTO items VALUES(?1)", "INSERT INTO items VALUES(:id)",
                "INSERT INTO items VALUES(1)"]) {
                let err = @AssertThrows[DbException](raw.execute(sql, [DbValue.Integer(3)]))
                @Expect(err.reason, DbFailure.InvalidParameter)
            }
            let missing = @AssertThrows[DbException](raw.execute("INSERT INTO items VALUES(?)", []))
            @Expect(missing.reason, DbFailure.InvalidParameter)
            @ExpectThrows[DbException](raw.query("INSERT INTO items VALUES(1) RETURNING id", [], { _ => true }))
            @Expect(raw.query("SELECT id FROM items", [], { _ => true }), 0)
        } finally { raw.close() }
        raw.close()
        @ExpectThrows[IllegalStateException](raw.execute("DELETE FROM items", []))
    }
}

@Test
func queryStopsBeforeTheNextRowAndChecksBudgetsBeforeDelivery(): Unit {
    withFile { path =>
        let limits = SqliteLimits(maxRows: 1, maxParameterBytes: 3, maxRowBytes: 3)
        let conn = SqliteDriver(path, limits: limits).open()
        let seen = ArrayList<String>()
        let collect = { row: Array<DbValue> =>
            if (let DbValue.Text(text) <- row[0]) { seen.add(text) }
            true
        }
        try {
            let sql = "SELECT '猫' UNION ALL SELECT 'x'"
            @Expect(conn.query(sql, [], { row => collect(row); false }), 1)
            @Expect(@AssertThrows[DbException](conn.query(sql, [], collect)).reason, DbFailure.LimitExceeded)
            @Expect(conn.query("SELECT ?", [DbValue.Text("猫")], collect), 1)
            let arg = @AssertThrows[DbException](conn.query("SELECT ?", [DbValue.Text("猫x")], collect))
            @Expect(arg.reason, DbFailure.LimitExceeded)
            let row = @AssertThrows[DbException](conn.query("SELECT '猫','x'", [], collect))
            @Expect(row.reason, DbFailure.LimitExceeded)
            let invalid = @AssertThrows[DbException](conn.query("SELECT CAST(x'FF' AS TEXT)", [], collect))
            @Expect(invalid.reason, DbFailure.InvalidData)
            @Expect(seen.toArray(), ["猫", "猫", "猫"])
        } finally { conn.close() }
    }
}

@Test
func limitsRejectBeforeDeliveryAndNonFiniteNumbersNeverBecomeNull(): Unit {
    @ExpectThrows[IllegalArgumentException](SqliteLimits(maxRows: -1))
    @ExpectThrows[IllegalArgumentException](SqliteLimits(maxRowBytes: -1))
    @ExpectThrows[IllegalArgumentException](SqliteLimits(maxParameterBytes: 16777217))
    @ExpectThrows[IllegalArgumentException](SqliteLimits(maxSqlBytes: 0))
    @ExpectThrows[IllegalArgumentException](SqliteDriver(Path("relative.db")))
    withFile { path =>
        let limits = SqliteLimits(maxSqlBytes: 8, maxRows: 0)
        let raw = SqliteDriver(path, limits: limits).open()
        let reject: (Array<DbValue>) -> Bool = { _ => throw IllegalStateException("Unexpected row") }
        try {
            let beyond = @AssertThrows[DbException](raw.query("SELECT 1 ", [], reject))
            @Expect(beyond.reason, DbFailure.LimitExceeded)
            let zero = @AssertThrows[DbException](raw.query("SELECT 1", [], reject))
            @Expect(zero.reason, DbFailure.LimitExceeded)
            for (number in [Float64.NaN, Float64.Inf, -Float64.Inf]) {
                let bad = @AssertThrows[DbException](raw.query("SELECT ?", [DbValue.Real(number)], reject))
                @Expect(bad.reason, DbFailure.InvalidParameter)
            }
        } finally { raw.close() }
    }
}

@Test
func busyCommitRollsBackAndAllowsTheNextTransaction(): Unit {
    withFile { path =>
        let driver = SqliteDriver(path)
        let db = Database(driver, 1)
        let reader = driver.open()
        try {
            db.withSession<Unit>({ s => s.execute("CREATE TABLE items(id)") })
            reader.begin()
            // Retain the actual shared read lock so the writer can update but cannot commit.
            @Expect(reader.query("SELECT id FROM items", [], { _ => true }), 0)
            let staged = ArrayList<Int64>()
            let busy = @AssertThrows[DbException](db.transaction<Unit>({ s =>
                s.execute("INSERT INTO items VALUES(1)")
                staged.add(countRows(s))
            }))
            @Expect(staged.toArray(), [1])
            @Expect(busy.reason, DbFailure.Busy)
            reader.rollback()
            @Expect(db.withSession<Int64>(countRows), 0)
            db.transaction<Unit>({ s => s.execute("INSERT INTO items VALUES(2)") })
            @Expect(db.withSession<Int64>(countRows), 1)
        } finally {
            reader.close()
            db.close()
            db.awaitDrained()
        }
    }
}

@Test
func temporarySchemaCannotShadowAPersistentTableAcrossLeases(): Unit {
    withFile { path =>
        let driver = SqliteDriver(path)
        let db = Database(driver, 1)
        try {
            db.withSession<Unit>({ s => s.execute("CREATE TABLE items(id)") })
            for (sql in ["CREATE TEMP TABLE items(id)", "CREATE TEMP VIEW items AS SELECT 7 AS id",
                "CREATE TEMP TRIGGER t AFTER INSERT ON items BEGIN DELETE FROM items; END"]) {
                let refused = @AssertThrows[DbException](db.withSession<Unit>({ s => s.execute(sql) }))
                @Expect(refused.reason, DbFailure.InvalidStatement)
            }
            db.withSession<Unit>({ s => s.execute("INSERT INTO items VALUES(17)") })
            @Expect(db.withSession<Int64>(countRows), 1)
        } finally { db.close(); db.awaitDrained() }
        let connection = driver.open()
        try {
            @Expect(connection.query("SELECT id FROM items WHERE id=17", [], { _ => true }), 1)
        } finally { connection.close() }
    }
}

@Test
func stoppingTheFirstRowNeverEvaluatesTheSecond(): Unit {
    withFile { path =>
        let conn = SqliteDriver(path).open()
        try {
            let sql = "SELECT 1 UNION ALL SELECT abs(-9223372036854775808)"
            @Expect(conn.query(sql, [], { _ => false }), 1)
            let failed = @AssertThrows[DbException](conn.query(sql, [], { _ => true }))
            @Expect(failed.nativeStatus, 1)
        } finally { conn.close() }
    }
}

@Test
func scopeAndStopChecksProtectTheBorrowedConnection(): Unit {
    withFile { path =>
        let db = Database(SqliteDriver(path), 1)
        let stop = CancellationSource()
        stop.cancel()
        try {
            let cancelled = @AssertThrows[PoolException](db.withSession<Int64>(countRows, token: stop.token))
            @Expect(cancelled.reason, PoolFailure.Cancelled)
            let now = SystemClock().now()
            let expired = @AssertThrows[PoolException](db.withSession<Int64>(countRows, deadline: Some(now)))
            @Expect(expired.reason, PoolFailure.TimedOut)
            let escaped = db.withSession<DbSession>({ session =>
                session.execute("CREATE TABLE items(id)")
                @ExpectThrows[IllegalStateException](db.withSession<Int64>(countRows))
                @ExpectThrows[IllegalStateException](db.awaitDrained())
                session.query("SELECT 1", { _ =>
                    @ExpectThrows[IllegalStateException](countRows(session))
                    true
                })
                session
            })
            @ExpectThrows[IllegalStateException](countRows(escaped))
        } finally { db.close(); db.awaitDrained() }
        @Expect(@AssertThrows[PoolException](db.withSession<Int64>(countRows)).reason, PoolFailure.Closed)
    }
}
