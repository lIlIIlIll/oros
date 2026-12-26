/*
 * Adapted from Wirestack `native/http_files/wirestack_http_files.c` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros: descriptor-relative staging under a Linux provider lease
 * with atomic no-replace publication. This is an explicitly selected archive.
 */
#ifndef OROS_HTTP_FILES_H
#define OROS_HTTP_FILES_H

#include <stdint.h>

#if defined(__cplusplus)
extern "C" {
#endif

enum oros_http_files_status {
    OROS_HTTP_FILES_OK = 0,
    OROS_HTTP_FILES_INVALID_ARGUMENT = 1,
    OROS_HTTP_FILES_OUT_OF_MEMORY = 2,
    OROS_HTTP_FILES_NOT_FOUND = 3,
    OROS_HTTP_FILES_PERMISSION_DENIED = 4,
    OROS_HTTP_FILES_SYMLINK_REJECTED = 5,
    OROS_HTTP_FILES_NONREGULAR = 6,
    OROS_HTTP_FILES_LIMIT_EXCEEDED = 7,
    OROS_HTTP_FILES_ALREADY_EXISTS = 8,
    OROS_HTTP_FILES_CLOSED = 9,
    OROS_HTTP_FILES_FILE_CHANGED = 10,
    OROS_HTTP_FILES_SYSTEM_FAILURE = 11
};

/*
 * Ownership contract.
 *
 * `upload_begin` consumes its private Linux directory lease on every path.
 * `upload_abort` consumes a staged handle exactly once.
 *
 * `upload_prepare` never consumes the handle. `upload_publish` consumes it only
 * on success: after a failed publish the caller still owns a live handle and
 * must release it with `upload_abort`, which also removes the staging inode.
 * Never pass a handle to `upload_abort` after a successful publish.
 *
 * Publication never replaces an existing name. A target filesystem without
 * `renameat2(RENAME_NOREPLACE)` makes publication fail closed (errno
 * `EOPNOTSUPP`) rather than relying on a link/unlink rollback that can fail
 * after the destination is already visible.
 */
uint32_t oros_http_files_abi_version(void);

int32_t oros_http_files_classify_errno(int value);

int32_t oros_http_files_upload_begin(
    void *leased_root,
    const uint8_t *filename,
    uint64_t filename_size,
    uint64_t maximum_bytes,
    uint64_t *out_upload_handle,
    int64_t *out_native_code
);

int32_t oros_http_files_upload_write(
    uint64_t upload_handle,
    const uint8_t *input,
    uint64_t input_size,
    int64_t *out_native_code
);

int32_t oros_http_files_upload_prepare(
    uint64_t upload_handle,
    int64_t *out_native_code
);

int32_t oros_http_files_upload_publish(
    uint64_t upload_handle,
    int64_t *out_native_code
);

void oros_http_files_upload_abort(uint64_t upload_handle);

#if defined(__cplusplus)
}
#endif

#endif
