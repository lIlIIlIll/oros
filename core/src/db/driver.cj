package oros.db

import std.deriving.Derive

/// SQL NULL is distinct from empty text and an empty binary value. Blobs supplied
/// by callers are borrowed through binding. Each returned row owns its blob arrays.
public enum DbValue {
    | Null | Integer(Int64) | Real(Float64) | Text(String) | Blob(Array<Byte>)
}

@Derive[Equatable, ToString]
public enum DbFailure {
    | InvalidStatement | InvalidParameter | InvalidData | LimitExceeded | Busy | Constraint | Aborted | Native
}

/// A driver failure, retaining the native status when available. No SQL or bound values are logged.
public class DbException <: Exception {
    public let reason: DbFailure
    public let nativeStatus: Int32

    public init(reason: DbFailure, nativeStatus!: Int32 = 0) {
        super("Database ${reason}, status ${nativeStatus}")
        this.reason = reason
        this.nativeStatus = nativeStatus
    }

    protected override func getClassName(): String { "DbException" }
}

/// Explicit connection factory, potentially called concurrently. Each successful
/// call transfers one distinct, initially autocommit connection to its caller.
public interface DbDriver {
    func open(): DbConnection
}

/**
 * Exclusive synchronous driver connection. The owner serializes all access, including
 * close, but successive leases may run on different threads. No cursor outlives query.
 * Drivers must not allow SQL text to take over transaction control. Close consumes the
 * connection and rolls back any outstanding transaction, including after a failed commit.
 */
public interface DbConnection <: Resource {
    func begin(): Unit
    func commit(): Unit
    func rollback(): Unit
    func execute(sql: String, parameters: Array<DbValue>): Unit

    /// Deliver one owned row per call until EOF or false. Include the last delivered row in the count.
    func query(sql: String, parameters: Array<DbValue>, visit: (Array<DbValue>) -> Bool): Int64
}
