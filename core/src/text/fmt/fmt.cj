package oros.text.fmt

import oros.text.runeCount
import std.collection.{ArrayList, HashMap}

/*
 * Formatting is a pure function of its inputs: no writer, no global state, no
 * locale lookup. A caller that wants output collects the returned `String`.
 */

/* Padding side for a fixed-width field. */
public enum Align {
    | Left
    | Right
}

/*
 * Raised when a width cannot be satisfied without inventing or silently
 * dropping content. Overflow is a caller error, not a reason to truncate.
 */
public class FormatWidthError <: Exception {
    public init(message: String) { super(message) }
}

/*
 * Pads `text` to `width` runes. Width is counted in runes, not bytes, so a
 * multi-byte character occupies one column. A wider input is an error; the
 * single-byte fill must be ASCII.
 */
public func pad(text: String, width: Int64, align!: Align = Align.Left, fill!: Byte = 0x20): String {
    if (width < 0) { throw FormatWidthError("negative width") }
    if (fill >= 0x80) { throw FormatWidthError("fill byte must be ASCII") }
    let current = runeCount(text)
    if (current > width) {
        throw FormatWidthError("text of ${current} runes exceeds width ${width}")
    }
    let padding = width - current
    if (padding == 0) { return text }
    let fillBytes = Array<Byte>(padding, repeat: fill)
    let filler = String.fromUtf8(fillBytes)
    match (align) {
        case Align.Left => text + filler
        case Align.Right => filler + text
    }
}

/*
 * Formats an unsigned integer in a radix from 2 to 36 with optional zero
 * padding. The digit alphabet is lowercase, fixed, and independent of locale.
 */
public func unsigned(value: UInt64, radix!: Int64 = 10, width!: Int64 = 0): String {
    if (radix < 2 || radix > 36) { throw FormatWidthError("radix must be 2..36") }
    if (width < 0) { throw FormatWidthError("negative width") }
    let alphabet = "0123456789abcdefghijklmnopqrstuvwxyz"
    if (value == 0) {
        return pad("0", maxInt(width, 1), align: Align.Right, fill: 0x30)
    }
    let digits = ArrayList<String>()
    var remaining = value
    while (remaining != 0) {
        /* Slice one byte: `Byte.toString()` would yield the numeric value. */
        let index = Int64(remaining % UInt64(radix))
        digits.add(alphabet[index..index + 1])
        remaining = remaining / UInt64(radix)
    }
    let builder = StringBuilder()
    var index = digits.size - 1
    while (index >= 0) {
        builder.append(digits[index])
        index--
    }
    let text = builder.toString()
    pad(text, maxInt(width, text.size), align: Align.Right, fill: 0x30)
}

/* Signed form: one leading minus for negatives, magnitude in the chosen radix. */
public func signed(value: Int64, radix!: Int64 = 10, width!: Int64 = 0): String {
    if (width < 0) { throw FormatWidthError("negative width") }
    if (value >= 0) { return unsigned(UInt64(value), radix: radix, width: width) }
    let magnitude = if (value == Int64.Min) { UInt64(Int64.Max) + 1 } else { UInt64(-value) }
    /* Pad the magnitude, then prepend the sign: `00-42` would not parse. */
    let digits = unsigned(magnitude, radix: radix, width: maxInt(width - 1, 1))
    "-" + digits
}

/*
 * Fixed-point rendering with an explicit decimal count. `scale` must be a power
 * of ten up to 1e18: that precondition is what keeps the long division below
 * inside UInt64, instead of trading exactness for silent overflow. Extra
 * fraction digits are truncated, and truncation is toward zero.
 */
public func fixed(value: Int64, scale: Int64, decimals!: Int64 = 2): String {
    let power = powerOfTen(scale)
    if (power < 0 || decimals < 0 || decimals > power) {
        throw FormatWidthError("scale must be 10^k (k<=18) and decimals <= k")
    }
    let negative = value < 0
    let magnitude = if (value == Int64.Min) { UInt64(Int64.Max) + 1 } else { UInt64(if (negative) { -value } else { value }) }
    let scaleBits = UInt64(scale)
    let whole = magnitude / scaleBits
    var remainder = magnitude % scaleBits
    let head = unsigned(whole, width: 1)
    if (decimals == 0) { return if (negative) { "-" + head } else { head } }
    let digits = ArrayList<String>()
    for (_ in 0..decimals) {
        /* remainder < 10^k and 10^k <= 1e18, so this cannot overflow. */
        remainder = remainder * 10
        let digit = remainder / scaleBits
        digits.add(unsigned(digit, width: 1))
        remainder = remainder % scaleBits
    }
    let builder = StringBuilder()
    if (negative) { builder.append("-") }
    builder.append(head)
    builder.append(".")
    for (d in digits) { builder.append(d) }
    builder.toString()
}

/* Returns k when `scale == 10^k`, else -1. */
func powerOfTen(scale: Int64): Int64 {
    if (scale <= 0) { return -1 }
    var remaining = scale
    var power: Int64 = 0
    while (remaining > 1) {
        if (remaining % 10 != 0) { return -1 }
        remaining /= 10
        power++
    }
    power
}

func maxInt(left: Int64, right: Int64): Int64 { if (left > right) { left } else { right } }

/*
 * A minimal percent-style template: `{name}` is replaced from an explicit map.
 * Unknown names are an error; there is no environment or implicit lookup.
 */
public func template(source: String, values: HashMap<String, String>): String {
    let builder = StringBuilder()
    var index = 0
    while (index < source.size) {
        let ch = source[index]
        if (ch != 0x7B) {
            /* Copy the literal run up to the next placeholder: one byte at a
             * time would cut a multi-byte character in half. */
            let start = index
            while (index < source.size && source[index] != 0x7B) { index++ }
            builder.append(source[start..index])
            continue
        }
        let close = findClose(source, index + 1)
        if (close < 0) { throw FormatWidthError("unclosed placeholder at ${index}") }
        let name = source[index + 1..close]
        match (values.get(name)) {
            case Some(replacement) => builder.append(replacement)
            case None => throw FormatWidthError("unknown placeholder ${name}")
        }
        index = close + 1
    }
    builder.toString()
}

func findClose(source: String, from: Int64): Int64 {
    var index = from
    while (index < source.size) {
        if (source[index] == 0x7D) { return index }
        index++
    }
    -1
}

/*
 * Joins items with a separator. Kept here so callers do not reach for a
 * different quoting rule per site.
 */
public func join(items: Array<String>, separator!: String = ", "): String {
    let builder = StringBuilder()
    for (i in 0..items.size) {
        if (i > 0) { builder.append(separator) }
        builder.append(items[i])
    }
    builder.toString()
}
