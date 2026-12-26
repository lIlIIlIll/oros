package oros.log

import oros.text.fmt.pad
import std.collection.ArrayList

/*
 * A structured logger with an explicit sink and an explicit clock. Nothing here
 * reads the process clock or standard output implicitly: a test installs a fake
 * clock and a capture sink, and then the record stream is fully determined.
 */

/* Severity, ordered so filtering is a comparison rather than a set lookup. */
public enum Level {
    | Debug
    | Info
    | Warn
    | Error

    public func label(): String {
        match (this) {
            case Debug => "DEBUG"
            case Info => "INFO"
            case Warn => "WARN"
            case Error => "ERROR"
        }
    }

    /* Lower is more severe; filtering compares this value. */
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

/* One field of a record. Values are pre-rendered so the sink stays dumb. */
public class Field {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        this.name = name
        this.value = value
    }
}

/* A record is immutable once handed to a sink. */
public class Record {
    public let level: Level
    public let message: String
    internal let fieldValues: Array<Field>
    public prop fields: Array<Field> { get() { fieldValues.clone() } }
    public let timestampMillis: Int64

    init(level: Level, message: String, fields: Array<Field>, timestampMillis: Int64) {
        this.level = level
        this.message = message
        this.fieldValues = fields
        this.timestampMillis = timestampMillis
    }
}

/* Where records go. A sink must not throw for ordinary write failures; it
 * reports them so the caller can decide, and logging never aborts a program. */
public interface Sink {
    func write(record: Record): Unit
}

/* A formatter turns one record into a single line. */
public interface Formatter {
    func format(record: Record): String
}

/* Renders `time LEVEL message key=value ...` with fields in record order. */
public class KeyValueFormatter <: Formatter {
    public init() {}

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

/* Collects rendered lines; used by tests and by callers that batch. */
public class MemorySink <: Sink {
    private let captured = ArrayList<String>()
    private let formatter: Formatter

    public init(formatter!: Formatter = KeyValueFormatter()) { this.formatter = formatter }

    public func write(record: Record): Unit { captured.add(formatter.format(record)) }

    public func lines(): Array<String> { captured.toArray() }

    public func count(): Int64 { captured.size }

    public func clear(): Unit { captured.clear() }
}

/* Supplies the timestamp. Injectable so a record is reproducible. */
public interface Clock {
    func nowMillis(): Int64
}

public class FixedClock <: Clock {
    private var current: Int64

    public init(at: Int64) { this.current = at }

    public func nowMillis(): Int64 { current }

    public func set(at: Int64): Unit { current = at }
}

/*
 * The logger. `minimum` filters at the call site, so a filtered record is never
 * even built: the builder's `emit` checks before allocating fields.
 */
public class Logger {
    private let sink: Sink
    private let clock: Clock
    private let minimum: Level
    private let base = ArrayList<Field>()

    public init(sink: Sink, clock: Clock, minimum!: Level = Level.Debug) {
        this.sink = sink
        this.clock = clock
        this.minimum = minimum
    }

    /* Returns a logger with extra fields; the receiver is unchanged. */
    public func scope(name: String, value: String): Logger {
        let next = Logger(sink, clock, minimum: minimum)
        for (field in base.toArray()) { next.base.add(field) }
        next.base.add(Field(name, value))
        next
    }

    /* Lower rank is more severe, so a level passes when its rank is <= the floor. */
    public func enabled(level: Level): Bool { level.rank <= minimum.rank }

    public func log(level: Level, message: String, fields!: Array<Field> = []): Unit {
        if (!enabled(level)) { return }
        let all = ArrayList<Field>()
        for (field in base.toArray()) { all.add(field) }
        for (field in fields) { all.add(field) }
        sink.write(Record(level, message, all.toArray(), clock.nowMillis()))
    }

    public func debug(message: String, fields!: Array<Field> = []): Unit { log(Level.Debug, message, fields: fields) }

    public func info(message: String, fields!: Array<Field> = []): Unit { log(Level.Info, message, fields: fields) }

    public func warn(message: String, fields!: Array<Field> = []): Unit { log(Level.Warn, message, fields: fields) }

    public func error(message: String, fields!: Array<Field> = []): Unit { log(Level.Error, message, fields: fields) }
}

/* Small helpers so call sites do not build `Field` wrappers by hand. */
public func field(name: String, value: String): Field { Field(name, value) }

public func field(name: String, value: Int64): Field { Field(name, value.toString()) }

public func field(name: String, value: Bool): Field { Field(name, if (value) { "true" } else { "false" }) }
