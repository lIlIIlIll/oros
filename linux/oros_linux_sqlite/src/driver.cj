package oros_linux_sqlite

import oros.db.{DbConnection, DbDriver, DbException, DbFailure, DbValue}
import oros.path.Path
import std.sync.Mutex

/// Per-statement ceilings. Input parameter and output row budgets count integers and
/// reals as 8 bytes, NULL as 0, and text/blob by encoded length. Metadata is separate.
public struct SqliteLimits {
    public let maxSqlBytes: Int64
    public let maxParameterBytes: Int64
    public let maxRows: Int64
    public let maxRowBytes: Int64

    public init(maxSqlBytes!: Int64 = 65536, maxParameterBytes!: Int64 = 1048576,
        maxRows!: Int64 = 10000, maxRowBytes!: Int64 = 1048576) {
        if (maxSqlBytes <= 0 || maxSqlBytes > 1048576 || maxRows < 0) {
            throw IllegalArgumentException("Invalid SQL length or row count")
        }
        for (bound in [maxParameterBytes, maxRowBytes]) {
            if (bound < 0 || bound > 16777216) { throw IllegalArgumentException("Invalid SQL payload limit") }
        }
        this.maxSqlBytes = maxSqlBytes
        this.maxParameterBytes = maxParameterBytes
        this.maxRows = maxRows
        this.maxRowBytes = maxRowBytes
    }
}

foreign {
    func ol_sql_open(path: CString, readOnly: Int32, out: CPointer<CPointer<Unit>>): Int32
    func ol_sql_close(handle: CPointer<Unit>): Int32
    func ol_sql_control(handle: CPointer<Unit>, action: Int32): Int32
}

/// Opens a trusted absolute filename, creating it unless readOnly. No URI interpretation,
/// memory database, symlink following or busy retry. Use one positional '?' for each argument.
public class SqliteDriver <: DbDriver {
    private let filename: String
    private let limits: SqliteLimits
    private let readOnly: Bool

    public init(path: Path, limits!: SqliteLimits = SqliteLimits(), readOnly!: Bool = false) {
        if (!path.isAbsolute()) { throw IllegalArgumentException("SQLite requires an absolute path") }
        filename = path.toString()
        this.readOnly = readOnly
        this.limits = limits
    }

    public func open(): DbConnection {
        let connection = Connection(limits)
        connection.openFile(filename, readOnly)
        connection
    }
}

private class Connection <: DbConnection {
    private let limits: SqliteLimits
    private let gate = Mutex()
    private var handle = CPointer<Unit>()
    private var busy = false

    init(limits: SqliteLimits) { this.limits = limits }

    // Only before publication. No managed pin crosses a potentially blocking open.
    func openFile(filename: String, readOnly: Bool): Unit {
        let slot = LibC.malloc<CPointer<Unit>>()
        if (unsafe { slot.isNull() }) { throw DbException(DbFailure.Native) }
        try {
            let text = unsafe { LibC.mallocCString(filename) }
            if (unsafe { text.isNull() }) { throw DbException(DbFailure.Native) }
            try {
                requireOk(unsafe { ol_sql_open(text, if (readOnly) { 1 } else { 0 }, slot) })
                handle = unsafe { slot.read() }
            } finally { unsafe { LibC.free(text.getChars()) } }
        } finally { unsafe { LibC.free(slot) } }
    }

    // Operation ownership is claimed under the mutex; SQLite and row visitors run outside it.
    private func exclusive<R>(operation: (CPointer<Unit>) -> R): R {
        let current = synchronized(gate) {
            if (unsafe { handle.isNull() }) { throw IllegalStateException("Closed SQLite connection") }
            if (busy) { throw DbException(DbFailure.Busy) }
            busy = true
            handle
        }
        try { operation(current) } finally { synchronized(gate) { busy = false } }
    }

    private func control(action: Int32): Unit {
        exclusive { db => requireOk(unsafe { ol_sql_control(db, action) }) }
    }

    public func begin(): Unit { control(1) }
    public func commit(): Unit { control(2) }
    public func rollback(): Unit { control(3) }

    public func execute(sql: String, parameters: Array<DbValue>): Unit {
        let _ = exclusive { db => runStatement(db, sql, parameters, limits, None) }
    }

    public func query(sql: String, parameters: Array<DbValue>, visit: (Array<DbValue>) -> Bool): Int64 {
        exclusive { db => runStatement(db, sql, parameters, limits, Some(visit)) }
    }

    public func isClosed(): Bool { synchronized(gate) { unsafe { handle.isNull() } } }

    public func close(): Unit {
        let owned = synchronized(gate) {
            if (busy) { throw DbException(DbFailure.Busy) }
            let saved = handle
            handle = CPointer<Unit>()
            saved
        }
        if (unsafe { !owned.isNull() }) { requireOk(unsafe { ol_sql_close(owned) }) }
    }
}
