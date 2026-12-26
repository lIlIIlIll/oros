/* Exercise the public, independently distributed provider header and archive. */
#include "oros_tls_provider.h"
#include <stdio.h>
#include <string.h>

int main(void) {
    static const uint8_t key[] = "dGhlIHNhbXBsZSBub25jZQ==258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    static const char expected[] = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
    uint8_t output[31];
    uint64_t length = 99;
    memset(output, 0xa9, sizeof(output));
    if (oros_tls_websocket_sha1_base64(key, sizeof(key) - 1, output + 1, 28, &length) != OROS_TLS_PROVIDER_INVALID_ARGUMENT || length != 0) return 1;
    for (size_t i = 0; i < sizeof(output); i++) if (output[i] != 0xa9) return 2;
    if (oros_tls_websocket_sha1_base64(key, sizeof(key) - 1, output + 1, 29, &length) != OROS_TLS_PROVIDER_OK || length != 28 ||
        memcmp(output + 1, expected, sizeof(expected)) || output[0] != 0xa9 || output[30] != 0xa9) return 3;
    puts("PASS AWS-LC WebSocket ABI: 28-byte capacity rejected without output, 29-byte capacity exact RFC vector, NUL and sentinels");
    return 0;
}
