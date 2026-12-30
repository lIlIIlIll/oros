package oros.regex

import std.deriving.Derive

/**
 * 正则表达式的字节、捕获组和引擎预算，各上限均包含边界值。
 */
public struct RegexLimits {
    /**
     * 约束模式长度。
     *
     * @return 允许的最大 UTF-8 字节数。
     */
    public let maxPatternBytes: Int64
    /**
     * 约束每次匹配的输入长度。
     *
     * @return 允许的最大输入字节数。
     */
    public let maxInputBytes: Int64
    /**
     * 约束模式中的捕获组数量。
     *
     * @return 不含完整匹配组零的组数上限。
     */
    public let maxGroups: Int64
    /**
     * 限制匹配工作量，PCRE2 按起点计算，不是整次搜索的时限。
     *
     * @return 传给引擎的正匹配操作上限。
     */
    public let matchLimit: UInt32
    /**
     * 限制引擎匹配深度。
     *
     * @return 允许的最大深度。
     */
    public let depthLimit: UInt32
    /**
     * 限制匹配堆空间，PCRE2 仅对匹配帧计量。
     *
     * @return 以 KiB 表示的堆预算。
     */
    public let heapKiB: UInt32

    /**
     * 校验并保存一组正则资源限制。
     *
     * @param maxPatternBytes 模式字节上限，0 至 65536，默认 4096。
     * @param maxInputBytes 输入字节上限，0 至 16777216，默认 1048576。
     * @param maxGroups 捕获组上限，0 至 256，默认 32。
     * @param matchLimit 正的匹配操作上限，默认 100000。
     * @param depthLimit 正的深度上限，默认 256。
     * @param heapKiB 正的堆空间上限，单位 KiB，默认 1024。
     * @throws IllegalArgumentException 字节数或组数越界，或任一引擎预算为零。
     */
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

/**
 * 区分模式错误、资源超限和底层引擎失败。
 */
@Derive[Equatable, ToString]
public enum RegexFailure {
    /**
     * 模式不符合所选引擎的语法。
     */
    | InvalidPattern
    /**
     * 模式、输入、捕获组或引擎用量超过预算。
     */
    | LimitExceeded
    /**
     * 原生引擎报告其他失败。
     */
    | Native
}

/**
 * 携带失败分类、可选模式位置和原生状态的正则异常。
 */
public class RegexException <: Exception {
    /**
     * 标明失败类别。
     *
     * @return 模式错误、资源超限或原生失败。
     */
    public let reason: RegexFailure
    /**
     * 定位编译错误。
     *
     * @return 从零开始的 UTF-8 字节偏移，无法定位时为 None。
     */
    public let offset: ?Int64
    /**
     * 保留底层引擎诊断。
     *
     * @return 原生状态码，未指定时为零。
     */
    public let nativeStatus: Int32

    /**
     * 封装引擎返回的诊断信息。
     *
     * @param reason 正则失败分类。
     * @param offset 模式中的字节偏移，默认 None。
     * @param nativeStatus 原生状态码，默认零。
     */
    public init(reason: RegexFailure, offset!: ?Int64 = None, nativeStatus!: Int32 = 0) {
        super("Regex ${reason}, status ${nativeStatus}")
        this.reason = reason
        this.offset = offset
        this.nativeStatus = nativeStatus
    }
}

/**
 * 在 UTF-8 原始输入中标记左闭右开的字节区间，允许空匹配。
 */
public struct RegexSpan {
    /**
     * 标记区间首字节。
     *
     * @return 包含在区间内的起始偏移。
     */
    public let start: Int64
    /**
     * 标记区间结束位置。
     *
     * @return 不包含在区间内的结束偏移。
     */
    public let end: Int64

    /**
     * 按字节位置构造区间，此时不校验输入边界。
     *
     * @param start 非负起始偏移。
     * @param end 不小于起点的结束偏移。
     * @throws IllegalArgumentException 起点为负或终点在起点之前。
     */
    public init(start: Int64, end: Int64) {
        if (start < 0 || end < start) { throw IllegalArgumentException("Invalid regex span") }
        this.start = start
        this.end = end
    }
}

/**
 * 保留输入字符串和捕获区间快照的匹配结果，不依赖原生程序的生命周期。
 */
public class RegexMatch {
    private let input: String
    private let groups: Array<?RegexSpan>

    /**
     * 从后端提供的区间构建匹配结果，复制数组并校验 UTF-8 边界。
     *
     * @param input 执行匹配时的原始字符串。
     * @param groups 第零项必须表示完整匹配，其后至多 256 项，未参与的组用 None。
     * @throws IllegalArgumentException 缺少完整匹配、组过多、区间越界或端点切断 UTF-8 码点。
     */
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

    /**
     * 统计捕获组，包括未参与本次匹配的组。
     *
     * @return 不含第零组的捕获组数。
     */
    public prop groupCount: Int64 { get() { groups.size - 1 } }

    /**
     * 按组号查询原文中的匹配区间。
     *
     * @param index 从零到 groupCount，零表示完整匹配。
     * @return 左闭右开的字节区间，未参与时为 None。
     * @throws IndexOutOfBoundsException 组号越界。
     */
    public func span(index: Int64): ?RegexSpan { groups[index] }

    /**
     * 按组号提取匹配文本。
     *
     * @param index 从零到 groupCount，零表示完整匹配。
     * @return 未参与时为 None，参与但匹配为空时为包含空串的选项。
     * @throws IndexOutOfBoundsException 组号越界。
     */
    public func group(index: Int64): ?String {
        groups[index].map { part => input[part.start..part.end] }
    }
}

private func boundary(input: String, at: Int64): Bool {
    at == input.size || (input[at] & 0xc0u8) != 0x80u8
}

/**
 * 由调用方负责关闭的已编译程序，资源超限和引擎失败不作为未匹配处理。使用 PCRE2 后端时须串行匹配和关闭，重复关闭无副作用；已返回的结果仍可使用。
 */
public interface CompiledRegex <: Resource {
    /**
     * 在输入中搜索首个匹配片段。
     *
     * @param input 受输入字节预算约束的原文。
     * @return 找到的匹配结果，未匹配时为 None。
     * @throws RegexException 超过资源限制或引擎执行失败。
     * @throws IllegalStateException 使用已关闭的 PCRE2 程序。
     */
    func search(input: String): ?RegexMatch
    /**
     * 锚定输入两端进行匹配。引擎若支持重置起点的语法，报告的第零组可能短于输入。
     *
     * @param input 要整体匹配的原文。
     * @return 匹配成功时的各组区间，未匹配时为 None。
     * @throws RegexException 超过资源限制或引擎执行失败。
     * @throws IllegalStateException 使用已关闭的 PCRE2 程序。
     */
    func fullMatch(input: String): ?RegexMatch
}

/**
 * 显式选择的正则后端，不自动切换语法或放宽预算。
 */
public interface RegexEngine {
    /**
     * 按当前后端的语法和指定预算编译模式。
     *
     * @param pattern 待编译的模式文本。
     * @param limits 编译和后续匹配应遵守的资源限制。
     * @return 由调用方负责关闭的程序。
     * @throws RegexException 模式无效、资源超限或引擎编译失败。
     */
    func compile(pattern: String, limits!: RegexLimits): CompiledRegex
}
