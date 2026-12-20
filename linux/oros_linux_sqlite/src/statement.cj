package oros_linux_sqlite

import oros.db.{DbException, DbFailure, DbValue}

// Mirrors ol_sql_column in ol_sqlite.h. The native pointer is consumed synchronously
// while the statement remains on its current row and no other thread can step it.
@C
struct Column {
    var kind: Int32 = 0
    var size: Int32 = 0
    var integer: Int64 = 0
    var real: Float64 = 0.0
    var data: CPointer<Byte> = CPointer<Byte>()
}

foreign {
    func ol_sql_prepare(handle: CPointer<Unit>, sql: CString, count: Int32, query: Int32,
        out: CPointer<CPointer<Unit>>): Int32
    func ol_sql_bind_bytes(stmt: CPointer<Unit>, index: Int32, data: CPointer<Byte>, size: Int32, text: Int32): Int32
    func ol_sql_read(stmt: CPointer<Unit>, index: Int32, out: CPointer<Column>): Int32
    func sqlite3_bind_int64(stmt: CPointer<Unit>, index: Int32, value: Int64): Int32
    func sqlite3_bind_double(stmt: CPointer<Unit>, index: Int32, value: Float64): Int32
    func sqlite3_bind_null(stmt: CPointer<Unit>, index: Int32): Int32
    func sqlite3_step(stmt: CPointer<Unit>): Int32
    func sqlite3_column_count(stmt: CPointer<Unit>): Int32
    func sqlite3_finalize(stmt: CPointer<Unit>): Int32
}

private const Row: Int32 = 100
private const Done: Int32 = 101

// Extended result codes retain the primary status in the low byte. Adapter
// rejections have no SQLite status and never collide with engine errors.
func requireOk(status: Int32): Unit {
    if (status == 0) { return }
    if (status == -1) { throw DbException(DbFailure.InvalidStatement) }
    if (status == -2) { throw DbException(DbFailure.InvalidParameter) }
    let kind = match (status & 255) {
        case 1 | 23 => DbFailure.InvalidStatement
        case 5 | 6 => DbFailure.Busy
        case 18 => DbFailure.LimitExceeded
        case 19 => DbFailure.Constraint
        case _ => DbFailure.Native
    }
    throw DbException(kind, nativeStatus: status)
}

private func prepare(db: CPointer<Unit>, sql: String, count: Int64, query: Bool): CPointer<Unit> {
    if (sql.contains("\u{0}")) { throw DbException(DbFailure.InvalidStatement) }
    if (count > 1024) { throw DbException(DbFailure.LimitExceeded) }
    // Preparation can touch the schema on disk. Only native copies cross that wait.
    let out = LibC.malloc<CPointer<Unit>>()
    if (unsafe { out.isNull() }) { throw DbException(DbFailure.Native) }
    try {
        let text = unsafe { LibC.mallocCString(sql) }
        if (unsafe { text.isNull() }) { throw DbException(DbFailure.Native) }
        try {
            requireOk(unsafe { ol_sql_prepare(db, text, Int32(count), if (query) { 1 } else { 0 }, out) })
            unsafe { out.read() }
        } finally { unsafe { LibC.free(text.getChars()) } }
    } finally { unsafe { LibC.free(out) } }
}

private func bindBytes(stmt: CPointer<Unit>, index: Int32, data: Array<Byte>, text: Int32): Int32 {
    // Length was bounded before conversion. SQLite copies the bytes before unpinning.
    if (data.isEmpty()) { return unsafe { ol_sql_bind_bytes(stmt, index, CPointer<Byte>(), 0, text) } }
    unsafe {
        let pin = acquireArrayRawData(data)
        try { ol_sql_bind_bytes(stmt, index, pin.pointer, Int32(data.size), text) }
        finally { releaseArrayRawData(pin) }
    }
}

private func bind(stmt: CPointer<Unit>, index: Int32, item: DbValue): Unit {
    // The statement is live and exclusively owned. A raw string array is borrowed
    // read-only by the copy operation and is never exposed to the caller.
    let status = match (item) {
        case Null => unsafe { sqlite3_bind_null(stmt, index) }
        case Integer(value) => unsafe { sqlite3_bind_int64(stmt, index, value) }
        case Real(value) =>
            if (value.isNaN() || value.isInf()) { throw DbException(DbFailure.InvalidParameter) }
            unsafe { sqlite3_bind_double(stmt, index, value) }
        case Text(value) => bindBytes(stmt, index, unsafe { value.rawData() }, 1)
        case Blob(value) => bindBytes(stmt, index, value, 0)
    }
    requireOk(status)
}

private func payloadSize(value: DbValue): Int64 {
    match (value) {
        case Null => 0
        case Integer(_) | Real(_) => 8
        case Text(text) => text.size
        case Blob(bytes) => bytes.size
    }
}

private func bindAll(stmt: CPointer<Unit>, parameters: Array<DbValue>, maximum: Int64): Unit {
    var remaining = maximum
    for (i in 0..parameters.size) {
        let item = parameters[i]
        let size = payloadSize(item)
        if (size > remaining) { throw DbException(DbFailure.LimitExceeded) }
        remaining -= size
        bind(stmt, Int32(i + 1), item)
    }
}

func runStatement(db: CPointer<Unit>, sql: String, args: Array<DbValue>, limits: SqliteLimits,
    visitor: ?(Array<DbValue>) -> Bool): Int64 {
    if (sql.size > limits.maxSqlBytes) { throw DbException(DbFailure.LimitExceeded) }
    let stmt = prepare(db, sql, args.size, visitor.isSome())
    var completed = false
    try {
        bindAll(stmt, args, limits.maxParameterBytes)
        let rows = if (let Some(visit) <- visitor) {
            streamRows(stmt, limits, visit)
        } else {
            let status = unsafe { sqlite3_step(stmt) }
            if (status != Done) { requireOk(status) }
            0i64
        }
        completed = true
        rows
    } finally {
        // finalize consumes the statement even on failure. A failed step's status
        // is echoed by finalize and must not replace the primary error or visitor.
        let status = unsafe { sqlite3_finalize(stmt) }
        if (completed) { requireOk(status) }
    }
}

private func streamRows(stmt: CPointer<Unit>, limits: SqliteLimits, visit: (Array<DbValue>) -> Bool): Int64 {
    let column = LibC.malloc<Column>()
    if (unsafe { column.isNull() }) { throw DbException(DbFailure.Native) }
    var count: Int64 = 0
    try {
        while (true) {
            // No managed buffer is pinned during step. Re-read column count after
            // step in case SQLite recompiled SELECT * after a schema change.
            let status = unsafe { sqlite3_step(stmt) }
            if (status == Done) { break }
            if (status != Row) { requireOk(status) }
            if (count == limits.maxRows) { throw DbException(DbFailure.LimitExceeded) }
            let values = readRow(stmt, column, limits.maxRowBytes)
            count++
            if (!visit(values)) { break }
        }
        count
    } finally { unsafe { LibC.free(column) } }
}

private func readRow(stmt: CPointer<Unit>, slot: CPointer<Column>, maximum: Int64): Array<DbValue> {
    let width = Int64(unsafe { sqlite3_column_count(stmt) })
    let values = Array<DbValue>(width, repeat: DbValue.Null)
    var remaining = maximum
    for (i in 0..width) {
        requireOk(unsafe { ol_sql_read(stmt, Int32(i), slot) })
        let column = unsafe { slot.read() }
        let size = if (column.kind == 1 || column.kind == 2) { 8i64 } else { Int64(column.size) }
        if (size > remaining) { throw DbException(DbFailure.LimitExceeded) }
        remaining -= size
        values[i] = decode(column)
    }
    values
}

private func decode(column: Column): DbValue {
    match (column.kind) {
        case 1 => DbValue.Integer(column.integer)
        case 2 => DbValue.Real(column.real)
        case 3 | 4 =>
            // The driver has checked the byte length. Copy before advancing the
            // statement; for empty blobs SQLite may supply a null pointer.
            let bytes = Array<Byte>(Int64(column.size), repeat: 0)
            for (i in 0..bytes.size) { bytes[i] = unsafe { column.data.read(i) } }
            if (column.kind == 4) { return DbValue.Blob(bytes) }
            if (!String.checkUtf8Encoding(bytes)) { throw DbException(DbFailure.InvalidData) }
            DbValue.Text(String.fromUtf8(bytes))
        case 5 => DbValue.Null
        case _ => throw DbException(DbFailure.InvalidData)
    }
}
