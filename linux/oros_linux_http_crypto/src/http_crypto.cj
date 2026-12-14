/*
 * Linux WebSocket handshake crypto: `oros_linux_http_crypto`.
 *
 * Provides the public `oros.http.WebSocketCrypto` capability over the system
 * OpenSSL `libcrypto` (RAND_bytes and EVP_sha1). No cipher is implemented in
 * Cangjie here, and no TLS provider is imported: a consumer that needs
 * WebSocket handshakes selects this module explicitly.
 *
 * The native call surface is `native/oros_http_crypto.h`; every call copies in
 * a bounded byte array and copies out a bounded result, so no pointer or
 * descriptor escapes this adapter.
 */
package oros_linux_http_crypto

import oros.bytes.ByteView
import oros.http.{WebSocketCrypto, WebSocketErrorCode, WebSocketException}

/* Mirrors `native/oros_http_crypto.h`. */
private const HTTP_CRYPTO_OK: Int32 = 0
private const HTTP_CRYPTO_MAX_INPUT: Int64 = 1024
private const HTTP_SHA1_BASE64_BYTES: Int64 = 28

foreign {
    func oros_http_crypto_abi_version(): UInt32
    func oros_http_crypto_random(output: CPointer<UInt8>, size: UInt64): Int32
    func oros_http_crypto_sha1_base64(input: CPointer<UInt8>, size: UInt64,
        output: CPointer<UInt8>, capacity: UInt64, outSize: CPointer<UInt64>): Int32
}

/* The archive's own ABI constant; a mismatch is visible to the caller. */
public func httpCryptoAbiVersion(): UInt32 { unsafe { oros_http_crypto_abi_version() } }

/* `WebSocketCrypto` backed by the selected OpenSSL archive. */
public class OpenSslWebSocketCrypto <: WebSocketCrypto {
    public init() {}

    public func randomBytes(size: Int64): Array<Byte> {
        if (size <= 0 || size > HTTP_CRYPTO_MAX_INPUT) {
            throw WebSocketException(WebSocketErrorCode.CryptoFailure,
                "WebSocket random byte count is outside the provider bound")
        }
        let output = Array<Byte>(size, repeat: 0u8)
        let status = unsafe {
            let target = acquireArrayRawData(output)
            try {
                oros_http_crypto_random(target.pointer, UInt64(size))
            } finally {
                releaseArrayRawData(target)
            }
        }
        if (status != HTTP_CRYPTO_OK) {
            throw WebSocketException(WebSocketErrorCode.CryptoFailure,
                "OpenSSL RAND_bytes failed with status ${status}")
        }
        output
    }

    public func sha1Base64(input: Array<Byte>): String {
        if (input.size == 0 || Int64(input.size) > HTTP_CRYPTO_MAX_INPUT) {
            throw WebSocketException(WebSocketErrorCode.CryptoFailure,
                "WebSocket digest input is outside the provider bound")
        }
        let output = Array<Byte>(HTTP_SHA1_BASE64_BYTES, repeat: 0u8)
        let sizeOut = Array<UInt64>(1, repeat: 0u64)
        let status = unsafe {
            let source = acquireArrayRawData(input)
            let target = acquireArrayRawData(output)
            let sizePin = acquireArrayRawData(sizeOut)
            try {
                oros_http_crypto_sha1_base64(source.pointer, UInt64(input.size),
                    target.pointer, UInt64(output.size), sizePin.pointer)
            } finally {
                releaseArrayRawData(sizePin)
                releaseArrayRawData(target)
                releaseArrayRawData(source)
            }
        }
        if (status != HTTP_CRYPTO_OK) {
            throw WebSocketException(WebSocketErrorCode.CryptoFailure,
                "OpenSSL SHA-1 digest failed with status ${status}")
        }
        if (sizeOut[0] != UInt64(HTTP_SHA1_BASE64_BYTES)) {
            throw WebSocketException(WebSocketErrorCode.CryptoFailure,
                "OpenSSL digest reported an unexpected encoded length")
        }
        String.fromUtf8(output)
    }
}
