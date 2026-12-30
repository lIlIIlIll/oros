package oros.log

import oros.text.fmt.pad
import std.collection.ArrayList

/*
 * A structured logger with an explicit sink and an explicit clock. Nothing here
 * reads the process clock or standard output implicitly: a test installs a fake
 * clock and a capture sink, and then the record stream is fully determined.
 */

/**
 * 日志严重级别，按 rank 从小到大由严重到轻微排列。
 */
public enum Level {
    /**
     * 调试细节，排序值为 3。
     */
    | Debug
    /**
     * 常规信息，排序值为 2。
     */
    | Info
    /**
     * 警告信息，排序值为 1。
     */
    | Warn
    /**
     * 错误信息，排序值为 0。
     */
    | Error

    /**
     * 以大写英文标识级别。
     *
     * @return DEBUG、INFO、WARN 或 ERROR。
     */
    public func label(): String {
        match (this) {
            case Debug => "DEBUG"
            case Info => "INFO"
            case Warn => "WARN"
            case Error => "ERROR"
        }
    }

    /**
     * 提供过滤所用的排序值。
     *
     * @return 从错误的 0 到调试的 3，数值越小越严重。
     */
    public prop rank: Int64 {
        get() {
            match (this) {
                case Debug => 3
                case Info => 2
                case Warn => 1
                case Error => 0
            }
        }
    }
}

/**
 * 已将值转换为文本的日志字段。
 */
public class Field {
    /**
     * 标识字段。
     *
     * @return 格式化前的键名。
     */
    public let name: String
    /**
     * 保存字段内容。
     *
     * @return 预先渲染的值文本。
     */
    public let value: String

    /**
     * 用原始字符串构造字段，转义交给格式化器。
     *
     * @param name 字段键名。
     * @param value 已转换为字符串的内容。
     */
    public init(name: String, value: String) {
        this.name = name
        this.value = value
    }
}

/**
 * 日志输出端收到的不可变记录。
 */
public class Record {
    /**
     * 指明记录的严重程度。
     *
     * @return 写入时指定的级别。
     */
    public let level: Level
    /**
     * 保留尚未转义的消息。
     *
     * @return 调用者传入的消息正文。
     */
    public let message: String
    internal let fieldValues: Array<Field>
    /**
     * 按作用域字段在前、调用字段在后的顺序列出字段。
     *
     * @return 字段数组的浅副本，修改数组不影响记录。
     */
    public prop fields: Array<Field> { get() { fieldValues.clone() } }
    /**
     * 标记记录创建时刻。
     *
     * @return 由注入时钟提供的毫秒数。
     */
    public let timestampMillis: Int64

    init(level: Level, message: String, fields: Array<Field>, timestampMillis: Int64) {
        this.level = level
        this.message = message
        this.fieldValues = fields
        this.timestampMillis = timestampMillis
    }
}

/**
 * 同步接收日志记录的输出端，普通写入失败不应通过抛异常报告。
 */
public interface Sink {
    /**
     * 处理一条通过级别过滤的日志。
     *
     * @param record 包含时间戳和字段的不可变记录。
     */
    func write(record: Record): Unit
}

/**
 * 将一条结构化记录渲染成一行文本。
 */
public interface Formatter {
    /**
     * 格式化一条日志。
     *
     * @param record 待渲染的记录。
     * @return 供输出端使用的单行文本。
     */
    func format(record: Record): String
}

/**
 * 按时间、级别、消息、键值对的顺序渲染日志。
 */
public class KeyValueFormatter <: Formatter {
    /**
     * 创建使用空格分隔各部分的格式化器。
     */
    public init() {}

    /**
     * 将级别补齐到五列，按原顺序输出字段。空串或含空格、双引号、等号、换行、回车或制表符的文本加双引号并转义。
     *
     * @param record 待格式化的日志。
     * @return 不附加行尾换行符的键值文本。
     */
    public func format(record: Record): String {
        let builder = StringBuilder()
        builder.append(record.timestampMillis.toString())
        builder.append(" ")
        builder.append(pad(record.level.label(), 5, fill: 0x20))
        builder.append(" ")
        /* The message is escaped too: one record is one physical line. */
        builder.append(quoteIfNeeded(record.message))
        for (field in record.fieldValues) {
            builder.append(" ")
            builder.append(quoteIfNeeded(field.name))
            builder.append("=")
            builder.append(quoteIfNeeded(field.value))
        }
        builder.toString()
    }
}

/* Quotes a value only when it would otherwise be ambiguous. */
func quoteIfNeeded(value: String): String {
    var needsQuote = value.size == 0
    for (i in 0..value.size) {
        let byte = value[i]
        if (byte == 0x20 || byte == 0x22 || byte == 0x3D || byte == 0x0A || byte == 0x09 ||
            byte == 0x0D) {
            needsQuote = true
            break
        }
    }
    if (!needsQuote) { return value }
    let builder = StringBuilder()
    builder.append("\"")
    var runStart: Int64 = 0
    var index: Int64 = 0
    while (index < value.size) {
        let byte = value[index]
        if (byte != 0x22 && byte != 0x5C && byte != 0x0A && byte != 0x09 && byte != 0x0D) {
            index++
            continue
        }
        if (index > runStart) { builder.append(value[runStart..index]) }
        if (byte == 0x22) {
            builder.append("\\\"")
        } else if (byte == 0x5C) {
            builder.append("\\\\")
        } else if (byte == 0x0A) {
            builder.append("\\n")
        } else if (byte == 0x0D) {
            builder.append("\\r")
        } else {
            builder.append("\\t")
        }
        index++
        runStart = index
    }
    if (index > runStart) { builder.append(value[runStart..index]) }
    builder.append("\"")
    builder.toString()
}

/**
 * 在内存中按写入顺序保存已格式化的日志行，适用于测试或批量读取。
 */
public class MemorySink <: Sink {
    private let captured = ArrayList<String>()
    private let formatter: Formatter

    /**
     * 创建空的日志行集合。
     *
     * @param formatter 写入时使用的格式化器，默认使用 KeyValueFormatter。
     */
    public init(formatter!: Formatter = KeyValueFormatter()) { this.formatter = formatter }

    /**
     * 先格式化再追加一行，格式化失败时不追加。
     *
     * @param record 待保存的记录。
     */
    public func write(record: Record): Unit { captured.add(formatter.format(record)) }

    /**
     * 复制当前保存的所有行。
     *
     * @return 按写入顺序排列的快照，后续清空不影响它。
     */
    public func lines(): Array<String> { captured.toArray() }

    /**
     * 统计当前保留的日志。
     *
     * @return 自创建或上次清空后保存的行数。
     */
    public func count(): Int64 { captured.size }

    /**
     * 移除所有已保存的行，保留格式化器。
     */
    public func clear(): Unit { captured.clear() }
}

/**
 * 为日志记录提供可注入的毫秒时间戳。
 */
public interface Clock {
    /**
     * 读取当前日志时间。
     *
     * @return 由实现定义时间基准的毫秒数。
     */
    func nowMillis(): Int64
}

/**
 * 仅在显式设置时变化的日志时钟。
 */
public class FixedClock <: Clock {
    private var current: Int64

    /**
     * 设置起始时间戳。
     *
     * @param at 初始毫秒数。
     */
    public init(at: Int64) { this.current = at }

    /**
     * 读取最近一次设置的时间。
     *
     * @return 不随系统时间自动推进的毫秒值。
     */
    public func nowMillis(): Int64 { current }

    /**
     * 直接替换时间戳，允许回退。
     *
     * @param at 新的毫秒值。
     */
    public func set(at: Int64): Unit { current = at }
}

/**
 * 使用指定时钟和输出端同步记录结构化日志，过滤掉的记录不读取时钟。
 */
public class Logger {
    private let sink: Sink
    private let clock: Clock
    private let minimum: Level
    private let base = ArrayList<Field>()

    /**
     * 创建没有作用域字段的日志器。
     *
     * @param sink 接收记录的输出端。
     * @param clock 提供毫秒时间戳的时钟。
     * @param minimum 最低严重级别，默认 Debug，允许所有级别。
     */
    public init(sink: Sink, clock: Clock, minimum!: Level = Level.Debug) {
        this.sink = sink
        this.clock = clock
        this.minimum = minimum
    }

    /**
     * 创建附加一个字段的子日志器，不改变原日志器。
     *
     * @param name 追加字段的名称，允许重复。
     * @param value 追加字段的文本内容。
     * @return 共享时钟、输出端和过滤阈值的新日志器。
     */
    public func scope(name: String, value: String): Logger {
        let next = Logger(sink, clock, minimum: minimum)
        for (field in base.toArray()) { next.base.add(field) }
        next.base.add(Field(name, value))
        next
    }

    /**
     * 检查给定级别能否通过过滤。
     *
     * @param level 待检查的严重级别。
     * @return 严重程度达到或超过阈值时为 true。
     */
    public func enabled(level: Level): Bool { level.rank <= minimum.rank }

    /**
     * 通过过滤后合并字段、读取时钟并同步写入。时钟和输出端的异常向调用者传播。
     *
     * @param level 本条日志的严重级别。
     * @param message 原始消息文本。
     * @param fields 追加在作用域字段后的字段，默认空数组。
     */
    public func log(level: Level, message: String, fields!: Array<Field> = []): Unit {
        if (!enabled(level)) { return }
        let all = ArrayList<Field>()
        for (field in base.toArray()) { all.add(field) }
        for (field in fields) { all.add(field) }
        sink.write(Record(level, message, all.toArray(), clock.nowMillis()))
    }

    /**
     * 按调试级别过滤并记录消息。
     *
     * @param message 调试消息正文。
     * @param fields 追加在作用域字段后的字段，默认空数组。
     */
    public func debug(message: String, fields!: Array<Field> = []): Unit { log(Level.Debug, message, fields: fields) }

    /**
     * 按信息级别过滤并记录消息。
     *
     * @param message 常规消息正文。
     * @param fields 追加在作用域字段后的字段，默认空数组。
     */
    public func info(message: String, fields!: Array<Field> = []): Unit { log(Level.Info, message, fields: fields) }

    /**
     * 按警告级别过滤并记录消息。
     *
     * @param message 警告消息正文。
     * @param fields 追加在作用域字段后的字段，默认空数组。
     */
    public func warn(message: String, fields!: Array<Field> = []): Unit { log(Level.Warn, message, fields: fields) }

    /**
     * 按错误级别过滤并记录消息。
     *
     * @param message 错误消息正文。
     * @param fields 追加在作用域字段后的字段，默认空数组。
     */
    public func error(message: String, fields!: Array<Field> = []): Unit { log(Level.Error, message, fields: fields) }
}

/**
 * 将文本直接包装为日志字段。
 *
 * @param name 字段键名。
 * @param value 无需预先转义的文本。
 * @return 保留原文的字段。
 */
public func field(name: String, value: String): Field { Field(name, value) }

/**
 * 将有符号整数转为十进制日志字段。
 *
 * @param name 字段键名。
 * @param value 待记录的整数。
 * @return 值为十进制文本的字段。
 */
public func field(name: String, value: Int64): Field { Field(name, value.toString()) }

/**
 * 将布尔值转为小写英文日志字段。
 *
 * @param name 字段键名。
 * @param value 待记录的布尔值。
 * @return 值为 true 或 false 文本的字段。
 */
public func field(name: String, value: Bool): Field { Field(name, if (value) { "true" } else { "false" }) }
