package oros.regex

import std.deriving.Derive

/// Inclusive byte, engine and capture budgets. maxGroups excludes group zero.
public struct RegexLimits {
    public let maxPatternBytes: Int64
    public let maxInputBytes: Int64
    public let maxGroups: Int64
    public let matchLimit: UInt32
    public let depthLimit: UInt32
    public let heapKiB: UInt32

    public init(maxPatternBytes!: Int64 = 4096, maxInputBytes!: Int64 = 1048576, maxGroups!: Int64 = 32,
        matchLimit!: UInt32 = 100000, depthLimit!: UInt32 = 256, heapKiB!: UInt32 = 1024) {
        if (maxPatternBytes < 0 || maxPatternBytes > 65536 || maxInputBytes < 0 || maxInputBytes > 16777216) {
            throw IllegalArgumentException("Invalid regex byte limits")
        }
        if (maxGroups < 0 || maxGroups > 256 || matchLimit == 0 || depthLimit == 0 || heapKiB == 0) {
            throw IllegalArgumentException("Invalid regex engine limits")
        }
        this.maxPatternBytes = maxPatternBytes
        this.maxInputBytes = maxInputBytes
        this.maxGroups = maxGroups
        this.matchLimit = matchLimit
        this.depthLimit = depthLimit
        this.heapKiB = heapKiB
    }
}

@Derive[Equatable, ToString]
public enum RegexFailure { | InvalidPattern | LimitExceeded | Native }

/// Compile errors include a zero-based UTF-8 byte offset when available.
public class RegexException <: Exception {
    public let reason: RegexFailure
    public let offset: ?Int64
    public let nativeStatus: Int32

    public init(reason: RegexFailure, offset!: ?Int64 = None, nativeStatus!: Int32 = 0) {
        super("Regex ${reason}, status ${nativeStatus}")
        this.reason = reason
        this.offset = offset
        this.nativeStatus = nativeStatus
    }
}

/// Half-open byte range in the original UTF-8 input, including empty matches.
public struct RegexSpan {
    public let start: Int64
    public let end: Int64

    public init(start: Int64, end: Int64) {
        if (start < 0 || end < start) { throw IllegalArgumentException("Invalid regex span") }
        this.start = start
        this.end = end
    }
}

/// A match keeps the input string and a private snapshot of the offsets, never the native program.
public class RegexMatch {
    private let input: String
    private let groups: Array<?RegexSpan>

    /// Provider entry. Element zero is mandatory. All present spans must be UTF-8 boundaries.
    public init(input: String, groups: Array<?RegexSpan>) {
        if (groups.isEmpty() || groups.size > 257 || groups[0].isNone()) {
            throw IllegalArgumentException("Invalid regex groups")
        }
        this.input = input
        this.groups = groups.clone()
        for (part in this.groups) {
            if (let Some(span) <- part) {
                if (span.end > input.size || !boundary(input, span.start) || !boundary(input, span.end)) {
                    throw IllegalArgumentException("Regex group outside UTF-8 boundaries")
                }
            }
        }
    }

    /// Number of capturing groups, excluding group zero (the whole match).
    public prop groupCount: Int64 { get() { groups.size - 1 } }

    /// None means the group did not participate. Invalid group numbers throw IndexOutOfBoundsException.
    public func span(index: Int64): ?RegexSpan { groups[index] }

    public func group(index: Int64): ?String {
        groups[index].map { part => input[part.start..part.end] }
    }
}

private func boundary(input: String, at: Int64): Bool {
    at == input.size || (input[at] & 0xc0u8) != 0x80u8
}

/// A caller-owned program. No match returns None, never a limit or engine failure.
public interface CompiledRegex <: Resource {
    func search(input: String): ?RegexMatch
    /// Anchor the engine at both ends. A provider's start-reset syntax can shorten reported group zero.
    func fullMatch(input: String): ?RegexMatch
}

/// Explicit provider. Compilation never falls back to a different grammar or weaker limits.
public interface RegexEngine {
    func compile(pattern: String, limits!: RegexLimits): CompiledRegex
}
