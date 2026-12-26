#include "ol_sqlite.h"
#include <stddef.h>
#include <sqlite3.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(sizeof(ol_sql_column) == 32 && offsetof(ol_sql_column, size) == 4 &&
               offsetof(ol_sql_column, integer) == 8 && offsetof(ol_sql_column, real) == 16 &&
               offsetof(ol_sql_column, data) == 24, "Unsupported SQLite column layout");

/* One exclusive caller. SQLite can reprepare during step, so authorization stays
   installed for the entire connection, not just the initial prepare. */
typedef struct {
    sqlite3 *db;
    int control;
} ol_sql_connection;

static int authorize(void *context, int action, const char *a, const char *b, const char *db, const char *trigger)
{
    (void)a;
    (void)b;
    (void)db;
    (void)trigger;
    const ol_sql_connection *connection = context;
    switch (action) {
        case SQLITE_TRANSACTION:
            return connection->control ? SQLITE_OK : SQLITE_DENY;
        /* A pooled connection can outlive its borrower. A temporary object
           could silently redirect queries made by a later, unrelated lease. */
        case SQLITE_CREATE_TEMP_TABLE:
        case SQLITE_CREATE_TEMP_VIEW:
        case SQLITE_CREATE_TEMP_INDEX:
        case SQLITE_CREATE_TEMP_TRIGGER:
        case SQLITE_CREATE_VTABLE:
        case SQLITE_SAVEPOINT:
        case SQLITE_ATTACH:
        case SQLITE_DETACH:
        case SQLITE_PRAGMA:
            return SQLITE_DENY;
        default:
            return SQLITE_OK;
    }
}

int32_t ol_sql_open(const char *path, int32_t read_only, void **out)
{
    if (!sqlite3_threadsafe()) {
        return SQLITE_MISUSE;
    }
    ol_sql_connection *connection = calloc(1, sizeof(*connection));
    if (!connection) {
        return SQLITE_NOMEM;
    }
    int access = read_only ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE);
    int flags = access | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_EXRESCODE;
    int status = sqlite3_open_v2(path, &connection->db, flags, NULL);
    /* SQLite may silently retry an existing file read-only after EACCES. */
    if (status == SQLITE_OK && !read_only && sqlite3_db_readonly(connection->db, "main") != 0) {
        status = SQLITE_READONLY;
    }
    if (status == SQLITE_OK) {
        /* Cap native allocations for individual SQL values, independent of the
           smaller managed row budget. The application supplies trusted SQL. */
        sqlite3_limit(connection->db, SQLITE_LIMIT_LENGTH, 16 * 1024 * 1024);
        sqlite3_limit(connection->db, SQLITE_LIMIT_SQL_LENGTH, 1024 * 1024);
        sqlite3_limit(connection->db, SQLITE_LIMIT_VARIABLE_NUMBER, 1024);
        sqlite3_limit(connection->db, SQLITE_LIMIT_COLUMN, 1024);
        status = sqlite3_set_authorizer(connection->db, authorize, connection);
    }
    if (status != SQLITE_OK) {
        sqlite3_close_v2(connection->db);
        free(connection);
        return status;
    }
    *out = connection;
    return SQLITE_OK;
}

int32_t ol_sql_close(void *handle)
{
    ol_sql_connection *connection = handle;
    /* The managed operation gate guarantees that no statement is live here. */
    int status = sqlite3_close_v2(connection->db);
    free(connection);
    return status;
}

int32_t ol_sql_control(void *handle, int32_t action)
{
    ol_sql_connection *connection = handle;
    const char *sql;
    switch (action) {
        case OL_SQL_BEGIN: sql = "BEGIN"; break;
        case OL_SQL_COMMIT: sql = "COMMIT"; break;
        case OL_SQL_ROLLBACK:
            /* A constraint or I/O failure can already have rolled back. */
            if (sqlite3_get_autocommit(connection->db)) {
                return SQLITE_OK;
            }
            sql = "ROLLBACK";
            break;
        default: return SQLITE_MISUSE;
    }
    connection->control = 1;
    int status = sqlite3_exec(connection->db, sql, NULL, NULL, NULL);
    connection->control = 0;
    return status;
}

static int validate_statement(sqlite3_stmt *stmt, const char *tail, int argc, int query)
{
    if (!stmt || tail[strspn(tail, " \t\r\n\f")] != '\0') {
        return OL_SQL_SHAPE;
    }
    int columns = sqlite3_column_count(stmt);
    if (query ? (!columns || !sqlite3_stmt_readonly(stmt)) : columns != 0) {
        return OL_SQL_SHAPE;
    }
    if (sqlite3_bind_parameter_count(stmt) != argc) {
        return OL_SQL_PARAMETERS;
    }
    for (int i = 1; i <= argc; ++i) {
        if (sqlite3_bind_parameter_name(stmt, i)) {
            return OL_SQL_PARAMETERS;
        }
    }
    return SQLITE_OK;
}

int32_t ol_sql_prepare(void *handle, const char *sql, int32_t argc, int32_t query, void **out)
{
    ol_sql_connection *connection = handle;
    sqlite3_stmt *stmt = NULL;
    const char *tail = NULL;
    int status = sqlite3_prepare_v3(connection->db, sql, -1, 0, &stmt, &tail);
    if (status == SQLITE_OK) {
        status = validate_statement(stmt, tail, argc, query);
    }
    if (status != SQLITE_OK) {
        sqlite3_finalize(stmt);
        return status;
    }
    *out = stmt;
    return SQLITE_OK;
}

int32_t ol_sql_bind_bytes(void *statement, int32_t index, const void *data, int32_t size, int32_t text)
{
    /* A NULL pointer would bind SQL NULL even for a zero-length value. TRANSIENT
       ends the managed borrow before this call returns, well before sqlite3_step. */
    const void *bytes = size == 0 ? (const void *)"" : data;
    if (text) {
        return sqlite3_bind_text(statement, index, bytes, size, SQLITE_TRANSIENT);
    }
    return sqlite3_bind_blob(statement, index, bytes, size, SQLITE_TRANSIENT);
}

int32_t ol_sql_read(void *statement, int32_t index, ol_sql_column *column)
{
    sqlite3_stmt *stmt = statement;
    *column = (ol_sql_column){ .type = sqlite3_column_type(stmt, index) };
    switch (column->type) {
        case SQLITE_INTEGER: column->integer = sqlite3_column_int64(stmt, index); break;
        case SQLITE_FLOAT: column->real = sqlite3_column_double(stmt, index); break;
        case SQLITE_NULL: break;
        case SQLITE_TEXT:
        case SQLITE_BLOB:
            column->data = column->type == SQLITE_TEXT ? (const void *)sqlite3_column_text(stmt, index)
                                                       : sqlite3_column_blob(stmt, index);
            column->size = sqlite3_column_bytes(stmt, index);
            if (!column->data && (column->type == SQLITE_TEXT || column->size != 0 ||
                                  sqlite3_errcode(sqlite3_db_handle(stmt)) == SQLITE_NOMEM)) {
                return SQLITE_NOMEM;
            }
            break;
        default: return SQLITE_MISMATCH;
    }
    return SQLITE_OK;
}
