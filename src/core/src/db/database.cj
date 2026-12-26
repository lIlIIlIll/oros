package oros.db

import oros.concurrent.CancellationToken
import oros.pool.{PoolLease, ResourcePool}
import oros.time.{Clock, MonotonicInstant, SystemClock}

private enum SessionState { | Ready | Running | Failed | Closed }

/**
 * One callback-scoped session. Calls must originate on the owning thread, not
 * recursively from a row visitor. A failed statement aborts the session even if
 * caught: a driver may have rolled back the transaction while reporting the error.
 */
public class DbSession {
    private let owner = Thread.currentThread.id
    private let connection: DbConnection
    private var state = SessionState.Ready

    init(connection: DbConnection) { this.connection = connection }

    private func requireReady(): Unit {
        if (Thread.currentThread.id != owner) { throw IllegalStateException("Session belongs to another thread") }
        match (state) {
            case Ready => ()
            case Running => throw IllegalStateException("Cannot reenter an active cursor")
            case Failed => throw DbException(DbFailure.Aborted)
            case Closed => throw IllegalStateException("Session has ended")
        }
    }

    private func statement<R>(body: () -> R): R {
        requireReady()
        state = SessionState.Running
        var success = false
        try {
            let result = body()
            success = true
            result
        } finally {
            state = if (success) { SessionState.Ready } else { SessionState.Failed }
        }
    }

    /// Execute one non-row-producing SQL statement. Use positional parameters, not interpolation.
    public func execute(sql: String, parameters!: Array<DbValue> = []): Unit {
        statement { => connection.execute(sql, parameters) }
    }

    /// Consume one row at a time. Returning false stops before fetching the next row.
    /// The returned count includes the row that stopped iteration. Row storage can be retained.
    public func query(sql: String, visit: (Array<DbValue>) -> Bool, parameters!: Array<DbValue> = []): Int64 {
        statement { => connection.query(sql, parameters, visit) }
    }

    func run<R>(body: (DbSession) -> R): R {
        try {
            let result = body(this)
            requireReady()
            result
        } finally { state = SessionState.Closed }
    }
}

/**
 * Thread-safe bounded facade over an explicitly selected driver. Pool cancellation
 * and same-domain deadlines apply only to admission, never to executing SQL. Do not
 * wait for another task that depends on this session's lease. No background workers.
 */
public class Database <: Resource {
    private let connections: ResourcePool<DbConnection>
    private let active = ThreadLocal<Bool>()

    public init(driver: DbDriver, capacity: Int64, maxWaiters!: Int64 = 64, clock!: Clock = SystemClock()) {
        connections = ResourcePool<DbConnection>(capacity, { => driver.open() }, { connection => connection.close() },
            maxWaiters: maxWaiters, clock: clock)
    }

    /// Execute synchronously in autocommit mode. Earlier successful statements are not rolled back.
    public func withSession<R>(body: (DbSession) -> R, token!: CancellationToken = CancellationToken.none,
        deadline!: ?MonotonicInstant = None): R {
        useConnection(body, false, token, deadline)
    }

    /// Commit only on normal completion of the callback and all statements. Otherwise
    /// roll back and discard the connection. Nested acquisition on this database is invalid.
    public func transaction<R>(body: (DbSession) -> R, token!: CancellationToken = CancellationToken.none,
        deadline!: ?MonotonicInstant = None): R {
        useConnection(body, true, token, deadline)
    }

    private func useConnection<R>(body: (DbSession) -> R, transactional: Bool, token: CancellationToken,
        deadline: ?MonotonicInstant): R {
        rejectSelfWait()
        active.set(Some(true))
        try {
            let lease = connections.borrow(token: token, deadline: deadline)
            executeLease(lease, body, transactional)
        } finally { active.set(None<Bool>) }
    }

    private func executeLease<R>(lease: PoolLease<DbConnection>, body: (DbSession) -> R, transactional: Bool): R {
        var began = false
        var success = false
        var primary: ?Exception = None
        try {
            let connection = lease.value
            let session = DbSession(connection)
            if (transactional) {
                connection.begin()
                began = true
            }
            let result = session.run(body)
            if (began) { connection.commit() }
            success = true
            result
        } catch (failure: Exception) {
            primary = Some(failure)
            throw failure
        } finally {
            if (success) {
                lease.close()
            } else {
                try {
                    if (began) { cleanup(primary, { => lease.value.rollback() }) }
                } finally { cleanup(primary, { => lease.discard() }) }
            }
        }
    }

    private func rejectSelfWait(): Unit {
        if (active.get().isSome()) { throw IllegalStateException("Database callback cannot wait on itself") }
    }

    /// Seal admission without revoking active sessions.
    public func close(): Unit { connections.close() }
    public func isClosed(): Bool { connections.isClosed() }

    /// Observe retirement after close; cancellation affects only this observation.
    public func awaitDrained(token!: CancellationToken = CancellationToken.none,
        deadline!: ?MonotonicInstant = None): Unit {
        rejectSelfWait()
        connections.awaitDrained(token: token, deadline: deadline)
    }
}

// Never replace the primary Exception or Error with a secondary Exception. Keep
// the caller's old cause chain and the secondary's own causes intact on Linux.
private func cleanup(primary: ?Exception, operation: () -> Unit): Unit {
    try { operation() } catch (secondary: Exception) {
        if (let Some(original) <- primary && !refEq(original, secondary)) {
            let detail = DbCleanupException(secondary)
            detail.causedBy = original.causedBy
            original.causedBy = Some(detail)
        }
    }
}

/// Rollback or discard failure attached via the original exception's causedBy chain.
public class DbCleanupException <: Exception {
    public let failure: Exception
    init(failure: Exception) {
        super("Database cleanup failed")
        this.failure = failure
    }
}
