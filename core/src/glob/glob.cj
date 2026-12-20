package oros.glob

import oros.path.Path
import std.collection.ArrayList

/**
 * Immutable POSIX glob, case sensitive, without normalization or filesystem access.
 * '?' consumes one scalar, '*' stays in one component, '**' alone spans whole components.
 * Character classes support ranges, leading ! or ^ negation, and backslash quoting within
 * components. Malformed escapes, classes and NUL throw IllegalArgumentException.
 */
public class Glob {
    private let absolute: Bool
    private let segments: Array<Segment>

    public init(pattern: String) {
        if (pattern.contains("\u{0}")) { throw IllegalArgumentException("NUL in glob") }
        absolute = pattern.startsWith("/")
        let parts = components(pattern)
        segments = Array<Segment>(parts.size, { i => compileSegment(parts[i]) })
    }

    /// Match the original spelling, including root and empty components. No exponential backtracking.
    public func matches(path: Path): Bool {
        if (path.isAbsolute() != absolute) { return false }
        // row[j] means the first j segments accept all components seen so far. A ** can
        // consume the new component (old cell) or no component (new cell to the left).
        let row = Array<Bool>(segments.size + 1, repeat: false)
        row[0] = true
        for (j in 0..segments.size) {
            if (let Recursive <- segments[j]) { row[j + 1] = row[j] }
        }
        for (part in components(path.toString())) {
            let runes = part.toRuneArray()
            var diagonal = row[0]
            row[0] = false
            for (j in 0..segments.size) {
                let old = row[j + 1]
                row[j + 1] = match (segments[j]) {
                    case Recursive => row[j] || old
                    case Component(tokens) => diagonal && matchComponent(tokens, runes)
                }
                diagonal = old
            }
        }
        row[segments.size]
    }
}

// String.split returns no items for empty input. The empty path still has one
// component, so an empty pattern or a single star can match it.
private func components(spelling: String): Array<String> {
    if (spelling.isEmpty()) { [""] } else { spelling.split("/") }
}

private enum Segment {
    | Recursive | Component(Array<Token>)
}

private enum Token {
    | Star | One | Literal(Rune) | CharacterSet(Bool, Array<(Rune, Rune)>)

    func accepts(value: Rune): Bool {
        match (this) {
            case Star => false
            case One => true
            case Literal(expected) => expected == value
            case CharacterSet(negated, ranges) =>
                for ((first, last) in ranges) {
                    if (first <= value && value <= last) { return !negated }
                }
                negated
        }
    }
}

// Once another star is reached, extending it can absorb any shift of an earlier match.
// Keep only the most recent restart point, never a pattern-by-text matrix.
private func matchComponent(tokens: Array<Token>, text: Array<Rune>): Bool {
    var next: Int64 = 0
    var pos: Int64 = 0
    var restart: ?Int64 = None
    var consumed: Int64 = 0
    while (pos < text.size) {
        if (next < tokens.size) {
            if (let Star <- tokens[next]) {
                next++
                restart = Some(next)
                consumed = pos
                continue
            }
            if (tokens[next].accepts(text[pos])) {
                next++
                pos++
                continue
            }
        }
        if (let Some(afterStar) <- restart) {
            consumed++
            pos = consumed
            next = afterStar
        } else {
            return false
        }
    }
    while (next < tokens.size) {
        if (let Star <- tokens[next]) { next++ } else { return false }
    }
    true
}

private func compileSegment(text: String): Segment {
    if (text == "**") { return Recursive }
    let runes = text.toRuneArray()
    let tokens = ArrayList<Token>()
    var index: Int64 = 0
    while (index < runes.size) {
        match (runes[index]) {
            case r'*' =>
                tokens.add(Star)
                index++
            case r'?' =>
                tokens.add(One)
                index++
            case r'[' =>
                let (token, end) = parseClass(runes, index + 1)
                tokens.add(token)
                index = end
            case _ =>
                let (value, end) = literal(runes, index)
                tokens.add(Literal(value))
                index = end
        }
    }
    Component(tokens.toArray())
}

private func literal(runes: Array<Rune>, start: Int64): (Rune, Int64) {
    let at = if (runes[start] == r'\\') { start + 1 } else { start }
    if (at == runes.size) { throw IllegalArgumentException("Dangling glob escape") }
    (runes[at], at + 1)
}

private func parseClass(runes: Array<Rune>, start: Int64): (Token, Int64) {
    let negated = start < runes.size && (runes[start] == r'!' || runes[start] == r'^')
    var index = if (negated) { start + 1 } else { start }
    let ranges = ArrayList<(Rune, Rune)>()
    while (index < runes.size && runes[index] != r']') {
        let (first, after) = literal(runes, index)
        index = after
        if (index + 1 < runes.size && runes[index] == r'-' && runes[index + 1] != r']') {
            let (last, end) = literal(runes, index + 1)
            if (last < first) { throw IllegalArgumentException("Reversed glob range") }
            ranges.add((first, last))
            index = end
        } else {
            ranges.add((first, first))
        }
    }
    if (index == runes.size || ranges.size == 0) { throw IllegalArgumentException("Unclosed or empty glob class") }
    (CharacterSet(negated, ranges.toArray()), index + 1)
}
