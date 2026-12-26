#ifndef OL_SQLITE_H
#define OL_SQLITE_H

#include <stdint.h>

/* Status is SQLite's extended result code, except for these adapter rejections. */
#define OL_SQL_SHAPE (-1)
#define OL_SQL_PARAMETERS (-2)
#define OL_SQL_BEGIN 1
#define OL_SQL_COMMIT 2
#define OL_SQL_ROLLBACK 3

/* Column data is borrowed only until the current row is advanced or finalized. */
typedef struct {
    int32_t type;
    int32_t size;
    int64_t integer;
    double real;
    const void *data;
} ol_sql_column;

int32_t ol_sql_open(const char *path, int32_t read_only, void **out);
int32_t ol_sql_close(void *handle);
int32_t ol_sql_control(void *handle, int32_t action);
int32_t ol_sql_prepare(void *handle, const char *sql, int32_t argc, int32_t query, void **out);
int32_t ol_sql_bind_bytes(void *statement, int32_t index, const void *data, int32_t size, int32_t text);
int32_t ol_sql_read(void *statement, int32_t index, ol_sql_column *column);

#endif
