/* Qualification-only GNU ld wraps. Each call still executes the pinned AWS-LC
 * provider; the witness inspects only its published request metadata. */
#include "oros_tls_provider.h"

#include <poll.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <unistd.h>

int32_t __real_oros_tls_engine_handshake_step(uint64_t handle, int32_t *step);
int32_t __real_oros_tls_engine_fail_external_signature(uint64_t handle);
void __real_oros_tls_engine_destroy(uint64_t handle);

static uint64_t pending;
static int witness = -1;
static int refused;

static void require(int condition) {
    if (!condition) _exit(125);
}

static int witness_fd(void) {
    const char *text = getenv("OROS_TLS_PENDING_WITNESS_FD");
    if (text == NULL) return -1;
    char *end = NULL;
    long fd = strtol(text, &end, 10);
    require(*end == '\0' && fd > 2 && fd <= INT32_MAX);
    return (int)fd;
}

static void emit(char value) {
    require(send(witness, &value, 1, MSG_NOSIGNAL | MSG_DONTWAIT) == 1);
}

static void await_permit(char expected) {
    struct pollfd fd = { .fd = witness, .events = POLLIN };
    char byte;
    require(poll(&fd, 1, 10000) == 1 && recv(witness, &byte, 1, MSG_DONTWAIT) == 1 && byte == expected);
}

int32_t __wrap_oros_tls_engine_handshake_step(uint64_t handle, int32_t *step) {
    int32_t result = __real_oros_tls_engine_handshake_step(handle, step);
    if (result == OROS_TLS_PROVIDER_OK && *step == OROS_TLS_ENGINE_NEED_SIGNATURE && witness_fd() >= 0) {
        require(pending == 0);
        pending = handle;
        witness = witness_fd();
        uint16_t scheme = 0;
        uint64_t request_size = 0, ciphertext = 0;
        require(oros_tls_engine_external_signature_request(handle, &scheme, NULL, 0, &request_size) == OROS_TLS_PROVIDER_OK);
        require(scheme == 0x0403 && request_size > 0);
        require(oros_tls_engine_pending_ciphertext(handle, &ciphertext) == OROS_TLS_PROVIDER_OK);
        emit(ciphertext ? 'P' : 'p');
        await_permit('C');
    }
    return result;
}

int32_t __wrap_oros_tls_engine_fail_external_signature(uint64_t handle) {
    int32_t result = __real_oros_tls_engine_fail_external_signature(handle);
    if (witness >= 0) {
        uint16_t scheme = 0;
        uint64_t size = 0;
        require(handle == pending && !refused && result == OROS_TLS_PROVIDER_OK);
        require(oros_tls_engine_external_signature_request(handle, &scheme, NULL, 0, &size) ==
                OROS_TLS_PROVIDER_INVALID_ARGUMENT);
        refused = 1;
        emit('F');
    }
    return result;
}

void __wrap_oros_tls_engine_destroy(uint64_t handle) {
    __real_oros_tls_engine_destroy(handle);
    if (witness >= 0) {
        require(handle == pending && refused);
        emit('D');
        await_permit('R');
    }
}
