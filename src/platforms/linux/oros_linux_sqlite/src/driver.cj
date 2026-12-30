package oros_linux_sqlite

import oros.db.{DbConnection, DbDriver, DbException, DbFailure, DbValue}
import oros.path.Path
import std.sync.Mutex

/**
 * 单条 SQLite 语句的资源上限。输入参数与输出行预算均将整数和浮点数计为 8 字节，`NULL` 计为 0 字节，文本和二进制按编码字节长度计；元数据不计入。
 */
public struct SqliteLimits {
    /**
     * 限制单条 SQL 文本的最大 UTF-8 字节数。
     *
     * @return 允许的 SQL 字节上限，范围 1 至 1048576。
     */
    public let maxSqlBytes: Int64
    /**
     * 限制单条语句全部绑定参数合计占用的最大字节数。
     *
     * @return 允许的参数字节预算，范围 0 至 16777216。
     */
    public let maxParameterBytes: Int64
    /**
     * 限制单次查询最多返回的结果行数。
     *
     * @return 允许的最大非负行数。
     */
    public let maxRows: Int64
    /**
     * 限制单行结果所有列合计占用的最大字节数。
     *
     * @return 允许的单行字节预算，范围 0 至 16777216。
     */
    public let maxRowBytes: Int64

    /**
     * 构造单条语句的资源限额配置。
     *
     * @param maxSqlBytes SQL 文本字节上限，1 至 1048576，默认 65536。
     * @param maxParameterBytes 参数总字节预算，0 至 16777216，默认 1048576。
     * @param maxRows 查询最大返回行数，须非负，默认 10000。
     * @param maxRowBytes 单行结果字节预算，0 至 16777216，默认 1048576。
     * @throws IllegalArgumentException 任一限额超出允许范围。
     */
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

/**
 * 打开受信绝对路径的 Linux SQLite 驱动。默认读写且可建库，只读模式不建库；不支持 URI、内存库、跟随符号链接或隐式忙重试，普通 SQL 仅支持逐个位置参数 `?`。
 */
public class SqliteDriver <: DbDriver {
    private let filename: String
    private let limits: SqliteLimits
    private let readOnly: Bool

    /**
     * 配置 SQLite 驱动，校验路径为绝对路径，调用 `open()` 时才实际打开数据库文件。
     *
     * @param path 受信数据库文件的绝对路径。
     * @param limits 应用于所开连接每条语句的资源上限，默认 `SqliteLimits()`。
     * @param readOnly 是否以只读模式打开，默认 `false`；为 `true` 时不会创建新库。
     * @throws IllegalArgumentException 路径不是绝对路径。
     */
    public init(path: Path, limits!: SqliteLimits = SqliteLimits(), readOnly!: Bool = false) {
        if (!path.isAbsolute()) { throw IllegalArgumentException("SQLite requires an absolute path") }
        filename = path.toString()
        this.readOnly = readOnly
        this.limits = limits
    }

    /**
     * 同步打开一条新的独立 SQLite 连接，由调用方负责关闭。不静默从读写降级为只读。
     *
     * @return 受配置限额约束的数据库连接。
     * @throws DbException 原生内存分配失败或打开数据库文件失败。
     */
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
