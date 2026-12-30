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

/**
 * 查询随模块链接的 OpenSSL WebSocket 加密原生归档 ABI 版本号，便于调用方核对制品一致性。
 *
 * @return 原生归档声明的无符号 32 位 ABI 版本号。
 */
public func httpCryptoAbiVersion(): UInt32 { unsafe { oros_http_crypto_abi_version() } }

/**
 * 基于系统 OpenSSL `libcrypto`（`RAND_bytes` 与 `EVP_sha1`）的 `oros.http.WebSocketCrypto` 实现；须由需要 WebSocket 握手的消费方显式选配，不导入 TLS 提供方。
 */
public class OpenSslWebSocketCrypto <: WebSocketCrypto {
    /**
     * 创建无状态的 OpenSSL WebSocket 加密提供方实例。
     */
    public init() {}

    /**
     * 调用 OpenSSL `RAND_bytes` 生成指定长度的随机字节序列，每次调用独立分配结果数组。
     *
     * @param size 所需随机字节数，范围为 1 至 1024。
     * @return 调用方独占的等长随机字节数组。
     * @throws WebSocketException 长度超出 1 至 1024 范围或底层 `RAND_bytes` 调用失败。
     */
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

    /**
     * 计算输入字节的 SHA-1 摘要并返回标准 Base64 编码字符串，专用于 RFC 6455 WebSocket 握手。
     *
     * @param input 待计算摘要的非空输入数组，长度范围为 1 至 1024 字节。
     * @return 固定 28 字节的 Base64 编码 SHA-1 摘要字符串。
     * @throws WebSocketException 输入为空、超过 1024 字节或底层 OpenSSL 摘要计算失败。
     */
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
