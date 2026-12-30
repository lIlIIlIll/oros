package oros.uuid

import oros.binary.{getU64BE, putU64BE}
import oros.bytes.ByteView
import oros.crypto.SecureRandom
import oros.text.asciiHexValue

/**
 * 符合 RFC 9562 的不可变 128 位标识符，解析时不限定版本或变体。
 */
public struct Uuid <: Equatable<Uuid> & Hashable & ToString {
    private let high: UInt64
    private let low: UInt64

    private init(high: UInt64, low: UInt64) {
        this.high = high
        this.low = low
    }

    // Derive expands outside the type on the target Daily and cannot access private words.
    /**
     * 逐位比较两个标识符。
     *
     * @param other 另一个 UUID。
     * @return 全部 128 位相同时为 true。
     */
    public operator func ==(other: Uuid): Bool { high == other.high && low == other.low }

    /**
     * 对完整的 128 位标识符计算哈希。
     *
     * @return 与逐位相等规则一致的哈希码。
     */
    public func hashCode(): Int64 {
        var hasher = DefaultHasher()
        hasher.write(high)
        hasher.write(low)
        hasher.finish()
    }

    /**
     * 解析带连字符的 8-4-4-4-12 格式，十六进制字母不区分大小写。
     *
     * @param text 恰好 36 字节的 UUID 文本。
     * @return 保留原始 128 位的标识符。
     * @throws IllegalArgumentException 长度、连字符位置或十六进制数字不合法。
     */
    public static func parse(text: String): Uuid {
        if (text.size != 36) { throw IllegalArgumentException("Expected 36 UUID bytes") }
        var high: UInt64 = 0
        var low: UInt64 = 0
        for (i in 0..36) {
            if (separator(i)) {
                if (text[i] != b'-') { throw IllegalArgumentException("Expected UUID separator") }
                continue
            }
            let digit = asciiHexValue(text[i]) ?? throw IllegalArgumentException("Invalid UUID digit")
            if (i < 18) {
                high = (high << 4) | UInt64(digit)
            } else {
                low = (low << 4) | UInt64(digit)
            }
        }
        Uuid(high, low)
    }

    /**
     * 按网络字节序读取并保存全部位，不保留输入视图。
     *
     * @param input 恰好 16 字节的视图。
     * @return 不受后续输入修改影响的标识符。
     * @throws IllegalArgumentException 视图长度不是 16 字节。
     */
    public static func fromBytes(input: ByteView): Uuid {
        if (input.size != 16) { throw IllegalArgumentException("UUID requires exactly 16 bytes") }
        Uuid(getU64BE(input, 0), getU64BE(input, 8))
    }

    /**
     * 同步索取 16 字节并设置版本和变体位，熵源失败时不回退到其他随机源。
     *
     * @param source 显式提供的安全随机源。
     * @return 符合 RFC 9562 变体的版本 4 标识符。
     * @throws IllegalStateException 随机源返回的字节数不是 16。
     * @throws Exception 随机源自身抛出的异常直接传播。
     */
    public static func v4(source: SecureRandom): Uuid {
        let bytes = source.randomBytes(16)
        if (bytes.size != 16) { throw IllegalStateException("Invalid entropy length") }
        bytes[6] = (bytes[6] & 0x0fu8) | 0x40u8
        bytes[8] = (bytes[8] & 0x3fu8) | 0x80u8
        fromBytes(ByteView(bytes))
    }

    /**
     * 按网络字节序导出标识符。
     *
     * @return 独立的 16 字节数组，修改它不影响标识符。
     */
    public func toBytes(): Array<Byte> {
        let bytes = Array<Byte>(16, repeat: 0)
        putU64BE(bytes, 0, high)
        putU64BE(bytes, 8, low)
        bytes
    }

    /**
     * 按规范格式渲染标识符。
     *
     * @return 以连字符分隔的 8-4-4-4-12 小写十六进制文本。
     */
    public func toString(): String {
        let result = Array<Byte>(36, repeat: b'-')
        var digit: Int64 = 0
        for (i in 0..36) {
            if (separator(i)) { continue }
            let word = if (digit < 16) { high } else { low }
            let shift = UInt64((15 - digit % 16) * 4)
            result[i] = "0123456789abcdef"[Int64((word >> shift) & 15)]
            digit++
        }
        String.fromUtf8(result)
    }
}

private func separator(i: Int64): Bool { i == 8 || i == 13 || i == 18 || i == 23 }
