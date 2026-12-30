package oros.semver

import oros.text.isAsciiDigit

/**
 * 不可变的 SemVer 2.0.0 版本，数值标识符不受机器整数位宽限制。
 */
public class SemVer <: ToString {
    private let spelling: String
    private let core: Array<String>
    private let prerelease: Array<String>

    private init(spelling: String, core: Array<String>, prerelease: Array<String>) {
        this.spelling = spelling
        this.core = core
        this.prerelease = prerelease
    }

    /**
     * 校验主、次、修订号及可选的预发布和构建标识。核心数字和纯数字预发布标识不能有多余前导零。
     *
     * @param text 完整版本文本，不带前缀或首尾空白。
     * @return 保留原文、可比较优先级的版本。
     * @throws IllegalArgumentException 版本结构、字符或前导零不符合规范。
     */
    public static func parse(text: String): SemVer {
        let plus = text.indexOf(b'+') ?? text.size
        if (plus < text.size) { validateIdentifiers(text[plus + 1..], false) }
        let version = text[0..plus]
        let dash = version.indexOf(b'-') ?? version.size
        let numbers = version[0..dash].split(".", 3)
        if (numbers.size != 3) { throw IllegalArgumentException("Expected major.minor.patch") }
        for (part in numbers) {
            if (!isDecimal(part) || leadingZero(part)) { throw IllegalArgumentException("Invalid version number") }
        }
        if (dash == version.size) { return SemVer(text, numbers, []) }
        let identifiers = version[dash + 1..]
        validateIdentifiers(identifiers, true)
        SemVer(text, numbers, identifiers.split("."))
    }

    /**
     * 还原通过校验的版本文本。
     *
     * @return 包括构建元数据在内的原始拼写。
     */
    public func toString(): String { spelling }

    /**
     * 按 SemVer 比较优先级，忽略构建元数据。同一核心版本下正式版高于预发布版。
     *
     * @param other 作为比较基准的版本。
     * @return 当前版本较低、相同、较高时分别为 -1、0、1。
     */
    public func comparePrecedence(other: SemVer): Int64 {
        for (i in 0..3) {
            let order = compareNumbers(core[i], other.core[i])
            if (order != 0) { return order }
        }
        let left = prerelease.size
        let right = other.prerelease.size
        if (left == 0 || right == 0) { return orderOf(right, left) }
        for (i in 0..min(left, right)) {
            let order = compareIdentifier(prerelease[i], other.prerelease[i])
            if (order != 0) { return order }
        }
        orderOf(left, right)
    }

    /**
     * 按优先级检查左闭右开区间，忽略构建元数据。
     *
     * @param lower 包含的下界版本。
     * @param upper 不包含的上界版本。
     * @return 处于区间时为 true，两端优先级相同则恒为 false。
     * @throws IllegalArgumentException 下界优先级高于上界。
     */
    public func inRange(lower: SemVer, upper: SemVer): Bool {
        if (lower.comparePrecedence(upper) > 0) { throw IllegalArgumentException("Reversed version interval") }
        comparePrecedence(lower) >= 0 && comparePrecedence(upper) < 0
    }
}

private func leadingZero(text: String): Bool { text.size > 1 && text[0] == b'0' }

private func isDecimal(text: String): Bool {
    for (i in 0..text.size) {
        if (!isAsciiDigit(text[i])) { return false }
    }
    !text.isEmpty()
}

private func isIdentifierLetter(c: Byte): Bool {
    c == b'-' || (c >= b'a' && c <= b'z') || (c >= b'A' && c <= b'Z')
}

private func validateIdentifiers(text: String, prerelease: Bool): Unit {
    var start: Int64 = 0
    var numeric = true
    for (i in 0..=text.size) {
        if (i == text.size || text[i] == b'.') {
            if (i == start) { throw IllegalArgumentException("Empty version identifier") }
            if (prerelease && numeric && leadingZero(text[start..i])) {
                throw IllegalArgumentException("Leading zero in numeric prerelease identifier")
            }
            start = i + 1
            numeric = true
        } else if (!isAsciiDigit(text[i])) {
            if (!isIdentifierLetter(text[i])) {
                throw IllegalArgumentException("Invalid version identifier")
            }
            numeric = false
        }
    }
}

private func orderOf(left: Int64, right: Int64): Int64 {
    if (left == right) { 0 } else if (left < right) { -1 } else { 1 }
}

private func lexical(left: String, right: String): Int64 {
    match (left.compare(right)) {
        case Ordering.LT => -1
        case Ordering.GT => 1
        case Ordering.EQ => 0
    }
}

private func compareNumbers(left: String, right: String): Int64 {
    if (left.size == right.size) { lexical(left, right) } else { orderOf(left.size, right.size) }
}

private func compareIdentifier(left: String, right: String): Int64 {
    let a = isDecimal(left)
    let b = isDecimal(right)
    if (a && b) { return compareNumbers(left, right) }
    if (a) { return -1 }
    if (b) { return 1 }
    lexical(left, right)
}
