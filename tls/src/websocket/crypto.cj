package oros_awslc.websocket

import oros.http.{WebSocketCrypto, WebSocketErrorCode, WebSocketException}

foreign {
    func oros_tls_websocket_random(output: CPointer<UInt8>, size: UInt64): Int32
    func oros_tls_websocket_sha1_base64(input: CPointer<UInt8>, size: UInt64, output: CPointer<UInt8>,
        capacity: UInt64, outSize: CPointer<UInt64>): Int32
}

/** Explicit RFC 6455 capability from the same static provider as TLS. SHA-1 here
 * is only the handshake Accept transformation, not a certificate verifier. */
public class AwsLcWebSocketCrypto <: WebSocketCrypto {
    public func randomBytes(size: Int64): Array<Byte> {
        if (size < 0) { throw IllegalArgumentException("Negative random byte count") }
        if (size == 0) { return Array<Byte>() }
        let bytes = Array<Byte>(size, repeat: 0)
        let status = unsafe {
            let pin = acquireArrayRawData(bytes)
            try { oros_tls_websocket_random(pin.pointer, UInt64(size)) } finally { releaseArrayRawData(pin) }
        }
        if (status != 0) { throw WebSocketException(WebSocketErrorCode.CryptoFailure, "AWS-LC WebSocket randomness unavailable") }
        bytes
    }

    public func sha1Base64(input: Array<Byte>): String {
        let output = Array<Byte>(29, repeat: 0xff) // 28 ASCII bytes plus the ABI's NUL
        let length = Array<UInt64>(1, repeat: 0)
        let status = unsafe {
            let src = acquireArrayRawData(input)
            try {
                let dst = acquireArrayRawData(output)
                try {
                    let n = acquireArrayRawData(length)
                    try { oros_tls_websocket_sha1_base64(src.pointer, UInt64(input.size), dst.pointer, UInt64(output.size), n.pointer) }
                    finally { releaseArrayRawData(n) }
                } finally { releaseArrayRawData(dst) }
            } finally { releaseArrayRawData(src) }
        }
        if (status != 0 || length[0] != 28 || output[28] != 0) {
            throw WebSocketException(WebSocketErrorCode.CryptoFailure, "AWS-LC WebSocket Accept calculation failed")
        }
        String.fromUtf8(output[..28])
    }
}
