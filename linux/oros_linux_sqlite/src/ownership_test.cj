package oros_linux_sqlite

import oros.concurrent.{CancellationSource, spawnScoped}
import oros.db.{Database, DbCleanupException, DbConnection, DbDriver, DbSession, DbValue}
import oros.path.Path
import oros.pool.{PoolException, PoolFailure}
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import std.collection.ArrayList
import std.sync.{AtomicInt64, SyncCounter}
import std.unittest.*
import std.unittest.testmacro.*

// Delegate every operation to SQLite. Faults are reported only after the real
// rollback and close; a close-only rollback cannot satisfy the event sequence.
private class TrackingDriver <: DbDriver {
    private let driver: SqliteDriver
    let events = ArrayList<String>()
    let rollbackFailure = IllegalArgumentException("after rollback")
    let closeFailure = IllegalArgumentException("after close")
    var reportFailure = false

    init(path: Path) { driver = SqliteDriver(path) }

    public func open(): DbConnection {
        let connection = driver.open()
        events.add("open")
        TrackingConnection(connection, this)
    }
}

private class TrackingConnection <: DbConnection {
    private let inner: DbConnection
    private let owner: TrackingDriver

    init(inner: DbConnection, owner: TrackingDriver) {
        this.inner = inner
        this.owner = owner
    }

    public func begin(): Unit { inner.begin(); owner.events.add("begin") }
    public func commit(): Unit { inner.commit(); owner.events.add("commit") }
    public func rollback(): Unit {
        inner.rollback()
        owner.events.add("rollback")
        if (owner.reportFailure) { throw owner.rollbackFailure }
    }
    public func execute(sql: String, params: Array<DbValue>): Unit { inner.execute(sql, params) }
    public func query(sql: String, params: Array<DbValue>, visit: (Array<DbValue>) -> Bool): Int64 {
        inner.query(sql, params, visit)
    }
    public func isClosed(): Bool { inner.isClosed() }
    public func close(): Unit {
        inner.close()
        owner.events.add("close")
        if (owner.reportFailure) { throw owner.closeFailure }
    }
}

private func nextCause(failure: Exception, expected: Exception): Exception {
    let cause = failure.causedBy ?? throw IllegalStateException("Lost cleanup error")
    let detail = (cause as DbCleanupException) ?? throw IllegalStateException("Wrong cleanup error")
    @Expect(refEq(detail.failure, expected))
    cause
}

@Test
func transactionPreservesBothCleanupErrorsAndDiscardsOnlyTheFailedLease(): Unit {
    withFile { path =>
        let driver = TrackingDriver(path)
        let db = Database(driver, 1)
        let original = IllegalArgumentException("body")
        let prior = IllegalArgumentException("prior")
        original.causedBy = Some(prior)
        try {
            db.transaction<Unit>({ s => s.execute("CREATE TABLE items(id)") })
            driver.reportFailure = true
            let caught = @AssertThrows[IllegalArgumentException](db.transaction<Unit>({ s =>
                s.execute("INSERT INTO items VALUES(1)")
                throw original
            }))
            driver.reportFailure = false
            @Expect(refEq(caught, original))
            let closeCause = nextCause(caught, driver.closeFailure)
            let rollbackCause = nextCause(closeCause, driver.rollbackFailure)
            @Expect(refEq(rollbackCause.causedBy ?? throw IllegalStateException("Missing prior"), prior))
            @Expect(db.withSession<Int64>(countRows), 0)
            @Expect(driver.events.toArray(), ["open", "begin", "commit", "begin", "rollback", "close", "open"])
        } finally { db.close() }
        @Expect(refEq(@AssertThrows[IllegalArgumentException](db.awaitDrained()), driver.closeFailure))
    }
}

private class BorrowClock <: Clock {
    private let system = SystemClock()
    let queued = SyncCounter(1)
    let draining = SyncCounter(1)
    private let registrations = AtomicInt64(0)
    public func now(): MonotonicInstant { system.now() }
    public func scheduleWake(at: MonotonicInstant, callback: () -> Unit): WakeToken {
        let result = system.scheduleWake(at, callback)
        if (registrations.fetchAdd(1) == 0) { queued.dec() } else { draining.dec() }
        result
    }
}

@Test
func queuedCancellationAndCloseCannotStealTheInFlightConnection(): Unit {
    withFile { path =>
        let clock = BorrowClock()
        let driver = TrackingDriver(path)
        let db = Database(driver, 1, clock: clock)
        db.withSession<Unit>({ s =>
            s.execute("CREATE TABLE items(id)")
            let other = spawnScoped { countRows(s) }
            @ExpectThrows[IllegalStateException](other.await())
        })
        let entered = SyncCounter(1)
        let resume = SyncCounter(1)
        let active = spawnScoped {
            db.transaction<Int64>({ session =>
                entered.dec()
                resume.waitUntilZero()
                session.execute("INSERT INTO items VALUES(9)")
                countRows(session)
            })
        }
        entered.waitUntilZero()
        let stop = CancellationSource()
        let deadline = Some(clock.now() + Duration.minute)
        let waiting = spawnScoped { db.withSession<Int64>(countRows, token: stop.token, deadline: deadline) }
        clock.queued.waitUntilZero()
        stop.cancel()
        @Expect(@AssertThrows[PoolException](waiting.await()).reason, PoolFailure.Cancelled)
        db.close()
        let drain = spawnScoped { db.awaitDrained(deadline: deadline) }
        clock.draining.waitUntilZero()
        @Expect(drain.tryAwait().isNone())
        resume.dec()
        @Expect(active.await(), 1)
        drain.await()
        @Expect(driver.events.toArray(), ["open", "begin", "commit", "close"])
    }
}
