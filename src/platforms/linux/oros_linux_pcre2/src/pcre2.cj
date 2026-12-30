package oros_linux_pcre2

import oros.regex.{CompiledRegex, RegexEngine, RegexException, RegexFailure, RegexLimits, RegexMatch, RegexSpan}
import std.sync.Mutex

// Mirrors ol_rx_build. groups is an input cap and becomes the actual count on success.
@C
struct Build {
    var program: CPointer<Unit> = CPointer<Unit>()
    var offset: Int64 = -1
    var matchLimit: UInt32 = 0
    var depthLimit: UInt32 = 0
    var heapKiB: UInt32 = 0
    var groups: UInt32 = 0
}

foreign {
    func ol_rx_compile(pattern: CPointer<Byte>, size: Int64, config: CPointer<Build>): Int32
    func ol_rx_match(program: CPointer<Unit>, input: CPointer<Byte>, size: Int64, whole: Int32,
        pairs: CPointer<Int64>, capacity: Int64): Int32
    func ol_rx_is_limit(status: Int32): Int32
    func ol_rx_free(program: CPointer<Unit>): Unit
}

private const NoMatch: Int32 = -1 // PCRE2_ERROR_NOMATCH

private func failure(status: Int32, at!: ?Int64 = None): RegexException {
    // Status classification is a pure integer operation in the linked PCRE2 shim.
    let kind = if (unsafe { ol_rx_is_limit(status) } != 0) {
        RegexFailure.LimitExceeded
    } else if (status > 0) {
        RegexFailure.InvalidPattern
    } else {
        RegexFailure.Native
    }
    RegexException(kind, offset: at, nativeStatus: status)
}

/**
 * 基于同步 PCRE2-8 解释器（启用 UTF 与 UCP，禁用 JIT）的 `oros.regex.RegexEngine` 实现。每个编译后的程序串行执行匹配和关闭。
 */
public class Pcre2Engine <: RegexEngine {
    /**
     * 创建无状态的 PCRE2 正则引擎实例。
     */
    public init() {}

    /**
     * 按给定安全限额编译单个正则表达式。`matchLimit` 按每个起始位置计数而非墙钟超时；`fullMatch` 锚定首尾时 `\K` 仍可重置第 0 组起点。
     *
     * @param pattern 待编译的 UTF-8 正则表达式源码，字节数不得超过 `limits.maxPatternBytes`。
     * @param limits 编译与匹配时的模式长度、匹配步数、递归深度、堆内存和捕获组上限。
     * @return 由调用方负责关闭的已编译正则程序；重复关闭无副作用，关闭后匹配抛 `IllegalStateException`。
     * @throws RegexException 模式超出长度限制、语法无效或底层 PCRE2 编译失败。
     */
    public func compile(pattern: String, limits!: RegexLimits): CompiledRegex {
        if (pattern.size > limits.maxPatternBytes) { throw RegexException(RegexFailure.LimitExceeded) }
        Program(pattern, limits)
    }
}

private func build(pattern: String, limits: RegexLimits): Build {
    var config = Build()
    config.matchLimit = limits.matchLimit
    config.depthLimit = limits.depthLimit
    config.heapKiB = limits.heapKiB
    config.groups = UInt32(limits.maxGroups)
    let slot = LibC.malloc<Build>()
    // The native slot owns no Cangjie reference. PCRE2 copies the bounded pattern
    // into its code block; it never writes through or retains the string pointer.
    unsafe {
        if (slot.isNull()) { throw RegexException(RegexFailure.Native) }
        try {
            slot.write(config)
            let bytes = acquireArrayRawData(pattern.rawData())
            let status = try {
                ol_rx_compile(bytes.pointer, pattern.size, slot)
            } finally { releaseArrayRawData(bytes) }
            let result = slot.read()
            if (status != 0) {
                let offset = if (result.offset < 0) { None<Int64> } else { Some(result.offset) }
                throw failure(status, at: offset)
            }
            result
        } finally { LibC.free(slot) }
    }
}

private class Program <: CompiledRegex {
    private let gate = Mutex()
    private let maximum: Int64
    private let pairs: Int64
    private var handle: CPointer<Unit>

    init(pattern: String, limits: RegexLimits) {
        maximum = limits.maxInputBytes
        let compiled = build(pattern, limits)
        pairs = (Int64(compiled.groups) + 1) * 2
        handle = compiled.program
    }

    public func search(input: String): ?RegexMatch { run(input, 0) }
    public func fullMatch(input: String): ?RegexMatch { run(input, 1) }

    private func run(input: String, whole: Int32): ?RegexMatch {
        let (status, offsets) = synchronized(gate) {
            if (unsafe { handle.isNull() }) { throw IllegalStateException("Closed regex program") }
            if (input.size > maximum) { throw RegexException(RegexFailure.LimitExceeded) }
            let result = Array<Int64>(pairs, repeat: 0)
            (matchBytes(input, whole, result), result)
        }
        if (status == NoMatch) { return None }
        if (status <= 0) { throw failure(status) }
        let groups = Array<?RegexSpan>(pairs / 2, { i =>
            let start = offsets[2 * i]
            if (start < 0) { None<RegexSpan> } else { Some(RegexSpan(start, offsets[2 * i + 1])) }
        })
        Some(RegexMatch(input, groups))
    }

    private func matchBytes(input: String, whole: Int32, offsets: Array<Int64>): Int32 {
        // Caller holds the program mutex. Distinct input/output pins are borrowed only
        // during bounded synchronous matching; the input address is read-only in C.
        unsafe {
            let subject = acquireArrayRawData(input.rawData())
            try {
                let output = acquireArrayRawData(offsets)
                try {
                    ol_rx_match(handle, subject.pointer, input.size, whole, output.pointer, offsets.size)
                } finally { releaseArrayRawData(output) }
            } finally { releaseArrayRawData(subject) }
        }
    }

    public func isClosed(): Bool { synchronized(gate) { unsafe { handle.isNull() } } }

    public func close(): Unit {
        synchronized(gate) {
            // No other call holds a reference once the mutex is obtained.
            unsafe {
                if (!handle.isNull()) {
                    ol_rx_free(handle)
                    handle = CPointer<Unit>()
                }
            }
        }
    }
}
