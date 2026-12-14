#include "oros_http_crypto.h"

#include <openssl/evp.h>
#include <openssl/rand.h>
#include <stdint.h>
#include <string.h>

static const char OROS_HTTP_CRYPTO_BASE64[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

int32_t oros_http_crypto_random(uint8_t *output, uint64_t size) {
    if (output == NULL || size == 0 || size > OROS_HTTP_CRYPTO_MAX_INPUT) {
        return OROS_HTTP_CRYPTO_INVALID_ARGUMENT;
    }
    if (RAND_bytes(output, (int)size) != 1) {
        return OROS_HTTP_CRYPTO_FAILURE;
    }
    return OROS_HTTP_CRYPTO_OK;
}

int32_t oros_http_crypto_sha1_base64(const uint8_t *input, uint64_t size,
    uint8_t *output, uint64_t capacity, uint64_t *out_size) {
    if (input == NULL || output == NULL || out_size == NULL || size == 0 ||
        size > OROS_HTTP_CRYPTO_MAX_INPUT) {
        return OROS_HTTP_CRYPTO_INVALID_ARGUMENT;
    }
    unsigned char digest[EVP_MAX_MD_SIZE];
    unsigned int digest_size = 0;
    if (EVP_Digest(input, (size_t)size, digest, &digest_size, EVP_sha1(), NULL) != 1) {
        return OROS_HTTP_CRYPTO_FAILURE;
    }
    if (digest_size != 20) {
        return OROS_HTTP_CRYPTO_FAILURE;
    }
    /* 20 raw bytes encode to 28 characters: 27 data characters and one '='. */
    const uint64_t encoded = 28u;
    if (capacity < encoded) {
        return OROS_HTTP_CRYPTO_INVALID_ARGUMENT;
    }
    uint64_t written = 0;
    uint32_t accumulator = 0;
    int bits = 0;
    for (unsigned int index = 0; index < digest_size; index++) {
        accumulator = (accumulator << 8) | (uint32_t)digest[index];
        bits += 8;
        while (bits >= 6) {
            bits -= 6;
            output[written++] = (uint8_t)OROS_HTTP_CRYPTO_BASE64[(accumulator >> bits) & 0x3f];
        }
    }
    if (bits > 0) {
        output[written++] = (uint8_t)OROS_HTTP_CRYPTO_BASE64[(accumulator << (6 - bits)) & 0x3f];
    }
    while (written < encoded) {
        output[written++] = (uint8_t)'=';
    }
    if (written != encoded) {
        return OROS_HTTP_CRYPTO_FAILURE;
    }
    *out_size = written;
    return OROS_HTTP_CRYPTO_OK;
}

uint32_t oros_http_crypto_abi_version(void) {
    return 1;
}
