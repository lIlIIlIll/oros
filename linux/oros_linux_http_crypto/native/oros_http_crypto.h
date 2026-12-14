#ifndef OROS_HTTP_CRYPTO_H
#define OROS_HTTP_CRYPTO_H

#include <stdint.h>

#if defined(__cplusplus)
extern "C" {
#endif

/*
 * WebSocket handshake crypto for the optional `oros_http_crypto` archive.
 *
 * This is the only implementation of a cipher in the Oros HTTP work: WebSocket
 * framing itself never contains one. The archive is built and selected on its
 * own; `oros` and `oros.http` do not link it, and a consumer that needs
 * WebSocket handshakes either selects it or supplies its own
 * `oros.http.WebSocketCrypto`.
 */

#define OROS_HTTP_CRYPTO_OK 0
#define OROS_HTTP_CRYPTO_INVALID_ARGUMENT 1
#define OROS_HTTP_CRYPTO_FAILURE 2

/* Bounded input: a handshake key plus the RFC 6455 GUID stays far below this. */
#define OROS_HTTP_CRYPTO_MAX_INPUT 1024u

uint32_t oros_http_crypto_abi_version(void);

/* Fills `output` with `size` cryptographically secure random bytes. */
int32_t oros_http_crypto_random(uint8_t *output, uint64_t size);

/* Writes the standard base64 of SHA-1(input) with no padding terminator. */
int32_t oros_http_crypto_sha1_base64(const uint8_t *input, uint64_t size,
    uint8_t *output, uint64_t capacity, uint64_t *out_size);

#if defined(__cplusplus)
}
#endif

#endif
