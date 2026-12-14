#define _GNU_SOURCE
#define _POSIX_C_SOURCE 200809L

/*
 * Adapted from Wirestack `native/http_files/wirestack_http_files.c` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros: the ABI prefix is `oros_http_files_`. Downloads resolve
 * beneath a directory descriptor using one kernel lookup. This archive is
 * optional; the default HTTP build does not link it.
 */
#include "oros_http_files.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

#include "../../native/ol_confined_open.h"
#include "../../native/ol_directory_private.h"

#define OROS_HTTP_FILES_UPLOAD_MAGIC UINT64_C(0x5753484655303031)
#define OROS_HTTP_FILES_MAXIMUM_FILENAME_BYTES UINT64_C(1024)

struct oros_http_files_upload {
    uint64_t magic;
    int root_descriptor;
    int descriptor;
    char *temporary_name;
    char *final_name;
    uint64_t maximum_bytes;
    uint64_t written;
    int prepared;
};

static uint64_t upload_sequence = 1u;

int32_t oros_http_files_classify_errno(int value) {
    switch (value) {
        case EINVAL:
            return OROS_HTTP_FILES_INVALID_ARGUMENT;
        case ENOENT:
        case ENOTDIR:
            return OROS_HTTP_FILES_NOT_FOUND;
        case EACCES:
        case EPERM:
            return OROS_HTTP_FILES_PERMISSION_DENIED;
        case ELOOP:
            return OROS_HTTP_FILES_SYMLINK_REJECTED;
        case EEXIST:
            return OROS_HTTP_FILES_ALREADY_EXISTS;
        default:
            return OROS_HTTP_FILES_SYSTEM_FAILURE;
    }
}

static int32_t fail_errno(int value, int64_t *out_native_code) {
    if (out_native_code != NULL) {
        *out_native_code = (int64_t)value;
    }
    return oros_http_files_classify_errno(value);
}

static char *copy_input(const uint8_t *value, uint64_t size, uint64_t maximum) {
    if (value == NULL || size == 0u || size > maximum || size > (uint64_t)SIZE_MAX - 1u) {
        errno = EINVAL;
        return NULL;
    }
    char *copy = (char *)malloc((size_t)size + 1u);
    if (copy == NULL) {
        errno = ENOMEM;
        return NULL;
    }
    memcpy(copy, value, (size_t)size);
    copy[size] = '\0';
    if (memchr(copy, '\0', (size_t)size) != NULL) {
        free(copy);
        errno = EINVAL;
        return NULL;
    }
    return copy;
}


/*
 * Publishes without replacing an existing name. Only `renameat2` with
 * `RENAME_NOREPLACE` is accepted: the `linkat` + two-`unlinkat` fallback can
 * fail after the destination is already visible, which would report a failed
 * publish for a file that exists. Fail closed instead.
 */
static int rename_without_replace(int directory, const char *source, const char *destination) {
#if !defined(SYS_renameat2)
    (void)directory;
    (void)source;
    (void)destination;
    errno = ENOSYS;
    return -1;
#else
    if (syscall(SYS_renameat2, directory, source, directory, destination, 1u) == 0) {
        return 0;
    }
    if (errno == ENOSYS || errno == EINVAL) {
        /* The target filesystem has no atomic no-replace rename. */
        errno = EOPNOTSUPP;
    }
    return -1;
#endif
}

static void destroy_upload(struct oros_http_files_upload *upload, int remove_temporary) {
    if (upload == NULL) {
        return;
    }
    if (upload->descriptor >= 0) {
        close(upload->descriptor);
        upload->descriptor = -1;
    }
    if (remove_temporary && upload->root_descriptor >= 0 && upload->temporary_name != NULL) {
        (void)unlinkat(upload->root_descriptor, upload->temporary_name, 0);
    }
    if (upload->root_descriptor >= 0) {
        close(upload->root_descriptor);
        upload->root_descriptor = -1;
    }
    upload->magic = 0u;
    free(upload->temporary_name);
    free(upload->final_name);
    free(upload);
}

uint32_t oros_http_files_abi_version(void) {
    return UINT32_C(2);
}

/* Turn a directory lease into one owned duplicate for staging. Release the
 * original lease before opening temporary storage or publication. */
static int stage_directory(void *lease, const char *name, int32_t *status, int64_t *out_native_code)
{
    int borrowed = ol_directory_leased_fd(lease);
    int duplicate = -1;
    struct stat existing;
    if (fstatat(borrowed, name, &existing, AT_SYMLINK_NOFOLLOW) == 0) {
        *status = OROS_HTTP_FILES_ALREADY_EXISTS;
    } else if (errno != ENOENT) {
        *status = fail_errno(errno, out_native_code);
    } else {
        duplicate = fcntl(borrowed, F_DUPFD_CLOEXEC, 0);
        *status = duplicate < 0 ? fail_errno(errno, out_native_code) : OROS_HTTP_FILES_OK;
    }
    ol_directory_unlease(lease);
    return duplicate;
}

int32_t oros_http_files_upload_begin(
    void *leased_root,
    const uint8_t *filename,
    uint64_t filename_size,
    uint64_t maximum_bytes,
    uint64_t *out_upload_handle,
    int64_t *out_native_code
) {
    if (out_upload_handle == NULL || out_native_code == NULL) {
        if (leased_root != NULL) { ol_directory_unlease(leased_root); }
        return OROS_HTTP_FILES_INVALID_ARGUMENT;
    }
    *out_upload_handle = 0u;
    *out_native_code = 0;
    if (leased_root == NULL) { return OROS_HTTP_FILES_CLOSED; }
    char *final_name = copy_input(filename, filename_size,
        OROS_HTTP_FILES_MAXIMUM_FILENAME_BYTES);
    if (final_name == NULL) {
        int saved = errno;
        ol_directory_unlease(leased_root);
        return saved == ENOMEM ? OROS_HTTP_FILES_OUT_OF_MEMORY : OROS_HTTP_FILES_INVALID_ARGUMENT;
    }
    if (!ol_confined_name_valid(final_name, (size_t)filename_size, 1)) {
        ol_directory_unlease(leased_root);
        free(final_name);
        return OROS_HTTP_FILES_INVALID_ARGUMENT;
    }
    int32_t status;
    int owned_directory = stage_directory(leased_root, final_name, &status, out_native_code);
    if (status != OROS_HTTP_FILES_OK) {
        free(final_name);
        return status;
    }

    struct oros_http_files_upload *upload =
        (struct oros_http_files_upload *)calloc(1u, sizeof(*upload));
    if (upload == NULL) {
        close(owned_directory);
        free(final_name);
        return OROS_HTTP_FILES_OUT_OF_MEMORY;
    }
    upload->root_descriptor = owned_directory;
    upload->descriptor = -1;
    upload->final_name = final_name;
    upload->maximum_bytes = maximum_bytes;

    char temporary[96];
    int descriptor = -1;
    for (unsigned int attempt = 0u; attempt < 128u; attempt++) {
        uint64_t sequence = __atomic_fetch_add(&upload_sequence, 1u, __ATOMIC_RELAXED);
        int length = snprintf(temporary, sizeof(temporary), ".wirestack-upload-%ld-%llu",
            (long)getpid(), (unsigned long long)sequence);
        if (length <= 0 || (size_t)length >= sizeof(temporary)) {
            destroy_upload(upload, 0);
            return OROS_HTTP_FILES_SYSTEM_FAILURE;
        }
        do {
            descriptor = openat(upload->root_descriptor, temporary,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
        } while (descriptor < 0 && errno == EINTR);
        if (descriptor >= 0 || errno != EEXIST) {
            break;
        }
    }
    if (descriptor < 0) {
        int saved = errno;
        destroy_upload(upload, 0);
        return fail_errno(saved, out_native_code);
    }
    upload->temporary_name = strdup(temporary);
    if (upload->temporary_name == NULL) {
        close(descriptor);
        upload->descriptor = -1;
        (void)unlinkat(upload->root_descriptor, temporary, 0);
        destroy_upload(upload, 0);
        return OROS_HTTP_FILES_OUT_OF_MEMORY;
    }
    upload->descriptor = descriptor;
    upload->magic = OROS_HTTP_FILES_UPLOAD_MAGIC;
    *out_upload_handle = (uint64_t)(uintptr_t)upload;
    return OROS_HTTP_FILES_OK;
}

int32_t oros_http_files_upload_write(
    uint64_t upload_handle,
    const uint8_t *input,
    uint64_t input_size,
    int64_t *out_native_code
) {
    if (out_native_code == NULL || (input == NULL && input_size != 0u) || input_size > (uint64_t)SSIZE_MAX) {
        return OROS_HTTP_FILES_INVALID_ARGUMENT;
    }
    *out_native_code = 0;
    struct oros_http_files_upload *upload =
        (struct oros_http_files_upload *)(uintptr_t)upload_handle;
    if (upload == NULL || upload->magic != OROS_HTTP_FILES_UPLOAD_MAGIC || upload->descriptor < 0) {
        return OROS_HTTP_FILES_CLOSED;
    }
    if (input_size > upload->maximum_bytes - upload->written) {
        return OROS_HTTP_FILES_LIMIT_EXCEEDED;
    }
    uint64_t offset = 0u;
    while (offset < input_size) {
        ssize_t count;
        do {
            count = write(upload->descriptor, input + offset, (size_t)(input_size - offset));
        } while (count < 0 && errno == EINTR);
        if (count <= 0) {
            return fail_errno(count < 0 ? errno : EIO, out_native_code);
        }
        offset += (uint64_t)count;
    }
    upload->written += input_size;
    return OROS_HTTP_FILES_OK;
}

int32_t oros_http_files_upload_prepare(
    uint64_t upload_handle,
    int64_t *out_native_code
) {
    if (out_native_code == NULL) {
        return OROS_HTTP_FILES_INVALID_ARGUMENT;
    }
    *out_native_code = 0;
    struct oros_http_files_upload *upload =
        (struct oros_http_files_upload *)(uintptr_t)upload_handle;
    if (upload == NULL || upload->magic != OROS_HTTP_FILES_UPLOAD_MAGIC ||
        upload->descriptor < 0 || upload->prepared) {
        return OROS_HTTP_FILES_CLOSED;
    }
    if (fsync(upload->descriptor) != 0) {
        return fail_errno(errno, out_native_code);
    }
    /* Keep the fail-closed 0600 mode used for the staging inode. */
    if (close(upload->descriptor) != 0) {
        upload->descriptor = -1;
        return fail_errno(errno, out_native_code);
    }
    upload->descriptor = -1;
    upload->prepared = 1;
    return OROS_HTTP_FILES_OK;
}

int32_t oros_http_files_upload_publish(
    uint64_t upload_handle,
    int64_t *out_native_code
) {
    if (out_native_code == NULL) {
        return OROS_HTTP_FILES_INVALID_ARGUMENT;
    }
    *out_native_code = 0;
    struct oros_http_files_upload *upload =
        (struct oros_http_files_upload *)(uintptr_t)upload_handle;
    if (upload == NULL || upload->magic != OROS_HTTP_FILES_UPLOAD_MAGIC ||
        upload->descriptor >= 0 || !upload->prepared) {
        return OROS_HTTP_FILES_CLOSED;
    }
    if (rename_without_replace(upload->root_descriptor, upload->temporary_name, upload->final_name) != 0) {
        return fail_errno(errno, out_native_code);
    }
    destroy_upload(upload, 0);
    return OROS_HTTP_FILES_OK;
}

void oros_http_files_upload_abort(uint64_t upload_handle) {
    struct oros_http_files_upload *upload =
        (struct oros_http_files_upload *)(uintptr_t)upload_handle;
    if (upload == NULL || upload->magic != OROS_HTTP_FILES_UPLOAD_MAGIC) {
        return;
    }
    destroy_upload(upload, 1);
}
