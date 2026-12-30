package oros.csv

import oros.serialization.{Limits, Map, Value, arrayOf}
import std.collection.{ArrayList, HashSet}

/*
 * RFC 4180 CSV over the shared value tree. Fields are always text: a CSV
 * reader that guesses numbers cannot round-trip `007` or `1e3`, so typing is
 * the caller's explicit job.
 */

/**
 * 区分 CSV 语法、预算和行结构错误。
 */
public enum Problem {
    /**
     * 输入结束时引号字段仍未闭合。
     */
    | UnterminatedQuote
    /**
     * 未加引号的字段含引号，或结束引号后有非法字符。
     */
    | StrayQuote
    /**
     * 字段数多于标题列数，或标题名称重复。
     */
    | TooManyFields
    /**
     * 字段不足、缺少指定列或行内没有字段。
     */
    | TooFewFields
    /**
     * 记录数或单字段解码字节数超过预算。
     */
    | LimitExceeded
    /**
     * 输入值不是行数组、行结构不符合要求或字段不是文本。
     */
    | InvalidShape
}

/**
 * 描述 CSV 解析或输出失败的类别和位置。
 */
public class CsvError <: Exception {
    /**
     * 区分失败原因。
     *
     * @return 可供程序判断的错误类别。
     */
    public let problem: Problem
    /**
     * 定位原输入中的问题字节。
     *
     * @return 从零开始的字节偏移，输出错误时可能为零。
     */
    public let offset: Int64
    /**
     * 定位解析时的物理行。
     *
     * @return 从 1 开始的行号，输出错误时可能没有对应行。
     */
    public let line: Int64
    /**
     * 定位解析时的行内位置。
     *
     * @return 从 1 开始的字节列号，输出错误时可能没有对应列。
     */
    public let column: Int64

    /**
     * 组合问题类别和位置，并将行列附加到消息。
     *
     * @param problem 错误的具体类别。
     * @param message 不含位置的诊断文本。
     * @param offset 相对输入起点的字节偏移。
     * @param line 诊断使用的行号。
     * @param column 诊断使用的列号。
     */
    public init(problem: Problem, message: String, offset: Int64, line: Int64, column: Int64) {
        super("${message} at ${line}:${column}")
        this.problem = problem
        this.offset = offset
        this.line = line
        this.column = column
    }
}

/**
 * 共同控制 CSV 的读写格式和预算，输出行结束符只影响渲染。
 */
public struct Options {
    /**
     * 指定两个相邻字段之间的分隔符。
     *
     * @return 单个 ASCII 字节。
     */
    public let separator: Byte
    /**
     * 控制是否以标题定义列名。
     *
     * @return 启用标题行时为 true。
     */
    public let header: Bool
    /**
     * 分别限制行数和字段长度。
     *
     * @return maxItems 包括标题行，maxTextBytes 按单字段解码后的 UTF-8 字节数计。
     */
    public let limits: Limits
    /**
     * 选择写出记录时的行结束符。
     *
     * @return true 使用 CRLF，false 使用 LF。
     */
    public let crlf: Bool

    /**
     * 指定分隔符、标题策略、读写预算和输出换行方式。
     *
     * @param separator ASCII 字节，默认逗号。
     * @param header 是否使用标题行，默认 true。
     * @param limits 记录及单字段预算，默认 Limits()。
     * @param crlf 是否输出 CRLF，默认 true。
     * @throws IllegalArgumentException 分隔符非 ASCII 或为双引号、CR、LF。
     */
    public init(separator!: Byte = 0x2C, header!: Bool = true, limits!: Limits = Limits(),
        crlf!: Bool = true) {
        if (separator >= 0x80) { throw IllegalArgumentException("separator must be ASCII") }
        if (separator == 0x22 || separator == 0x0A || separator == 0x0D) {
            throw IllegalArgumentException("separator cannot be a quote or newline")
        }
        this.separator = separator
        this.header = header
        this.limits = limits
        this.crlf = crlf
    }
}

/*
 * Parses the whole document. Quoted fields may contain separators, newlines
 * and doubled quotes; an unquoted field may not contain a quote at all, which
 * is what makes a malformed line fail at its exact offset instead of silently
 * reinterpreting the rest of the file.
 */
struct FieldPosition {
    let offset: Int64
    let line: Int64
    let column: Int64

    init(offset: Int64, line: Int64, column: Int64) {
        this.offset = offset
        this.line = line
        this.column = column
    }
}

struct Row {
    let fields: Array<String>
    let offset: Int64
    let line: Int64
    let positions: Option<Array<FieldPosition>>

    init(fields: Array<String>, offset: Int64, line: Int64, positions: Option<Array<FieldPosition>>) {
        this.fields = fields
        this.offset = offset
        this.line = line
        this.positions = positions
    }
}

/**
 * 解析整份 CSV，所有字段均保留为文本；引号内可含换行、分隔符及成对双引号。
 *
 * @param text 完整 CSV 文本。
 * @param options 读入策略，默认 Options()，首行为标题。
 * @return 有标题时为记录数组，否则为字段数组的数组；空输入得到空数组。
 * @throws CsvError 引号不合法、标题重复、列数不符或超过预算。
 */
public func parse(text: String, options!: Options = Options()): Value {
    let parsed = readRows(text, options)
    let rows = ArrayList<Array<String>>()
    for (row in parsed) { rows.add(row.fields) }
    let starts = parsed
    let map = Map()
    if (rows.size == 0) { return arrayOf(Array<Value>()) }
    if (!options.header) {
        let items = ArrayList<Value>()
        for (row in rows) { items.add(rowValue(row)) }
        return arrayOf(items.toArray())
    }
    let names = rows[0]
    requireUnique(names, starts[0].positions)
    let records = ArrayList<Value>()
    for (i in 1..rows.size) {
        let row = rows[i]
        if (row.size != names.size) {
            /* Report the row's own position, not its ordinal. */
            let start = starts[i]
            throw CsvError(if (row.size > names.size) { Problem.TooManyFields } else { Problem.TooFewFields },
                "row has ${row.size} fields but the header has ${names.size}",
                start.offset, start.line, 1)
        }
        let record = Map()
        for (j in 0..names.size) { record.put(names[j], Value.Text(row[j])) }
        records.add(Value.Record(record))
    }
    arrayOf(records.toArray())
}

/* A record model has one slot per name, so duplicates must fail loudly. */
func requireUnique(names: Array<String>, positions: Option<Array<FieldPosition>>): Unit {
    let seen = HashSet<String>()
    for (index in 0..names.size) {
        let name = names[index]
        if (seen.contains(name)) {
            let position = match (positions) {
                case Some(values) => values[index]
                case None => FieldPosition(0, 1, 1)
            }
            throw CsvError(Problem.TooManyFields, "duplicate column name ${name}",
                position.offset, position.line, position.column)
        }
        seen.add(name)
    }
}

func rowValue(row: Array<String>): Value {
    let items = ArrayList<Value>()
    for (field in row) { items.add(Value.Text(field)) }
    arrayOf(items.toArray())
}

func readRows(text: String, options: Options): Array<Row> {
    let rows = ArrayList<Row>()
    var row = ArrayList<String>()
    var field = ArrayList<Byte>()
    var index: Int64 = 0
    var line: Int64 = 1
    var column: Int64 = 1
    var quoted = false
    var fieldStarted = false
    var sawAny = false
    /* Captured when a row begins, so a later error can cite it. */
    var rowStart: Int64 = 0
    var rowLine: Int64 = 1
    var positions: Option<ArrayList<FieldPosition>> = if (options.header) {
        Some(ArrayList<FieldPosition>())
    } else { None }
    var fieldOffset: Int64 = 0
    var fieldLine: Int64 = 1
    var fieldColumn: Int64 = 1

    /* A trailing newline ends the last row without inventing an empty one. */
    while (index < text.size) {
        let byte = text[index]
        if (quoted) {
            if (byte == 0x22) {
                if (index + 1 < text.size && text[index + 1] == 0x22) {
                    if (field.size >= options.limits.maxTextBytes) {
                        throw CsvError(Problem.LimitExceeded, "field longer than ${options.limits.maxTextBytes} bytes",
                            index, line, column)
                    }
                    field.add(0x22)
                    index += 2
                    column += 2
                    continue
                }
                quoted = false
                index++
                column++
                /* A closing quote must be followed by a delimiter or newline. */
                if (index < text.size) {
                    let next = text[index]
                    if (next != options.separator && next != 0x0A && next != 0x0D) {
                        throw CsvError(Problem.StrayQuote, "characters after a closing quote",
                            index, line, column)
                    }
                }
                continue
            }
            if (field.size >= options.limits.maxTextBytes) {
                throw CsvError(Problem.LimitExceeded, "field longer than ${options.limits.maxTextBytes} bytes",
                    index, line, column)
            }
            field.add(byte)
            if (byte == 0x0A) {
                line++
                column = 1
            } else {
                column++
            }
            index++
            continue
        }
        if (byte == 0x22) {
            /* A quote opens a field only at its start. */
            if (fieldStarted) {
                throw CsvError(Problem.StrayQuote, "quote inside an unquoted field", index, line, column)
            }
            quoted = true
            fieldStarted = true
            sawAny = true
            index++
            column++
            continue
        }
        if (byte == options.separator) {
            row.add(String.fromUtf8(field.toArray()))
            if (options.header && rows.size == 0) {
                positions.getOrThrow().add(FieldPosition(fieldOffset, fieldLine, fieldColumn))
            }
            field = ArrayList<Byte>()
            fieldStarted = false
            sawAny = true
            index++
            column++
            fieldOffset = index
            fieldLine = line
            fieldColumn = column
            continue
        }
        if (byte == 0x0A || byte == 0x0D) {
            if (byte == 0x0D && index + 1 < text.size && text[index + 1] == 0x0A) {
                index++
            }
            row.add(String.fromUtf8(field.toArray()))
            if (options.header && rows.size == 0) {
                positions.getOrThrow().add(FieldPosition(fieldOffset, fieldLine, fieldColumn))
            }
            let fieldPositions: Option<Array<FieldPosition>> = if (options.header && rows.size == 0) {
                Some(positions.getOrThrow().toArray())
            } else { None }
            rows.add(Row(row.toArray(), rowStart, rowLine, fieldPositions))
            if (rows.size > options.limits.maxItems) {
                throw CsvError(Problem.LimitExceeded, "more than ${options.limits.maxItems} rows",
                    index, line, column)
            }
            row = ArrayList<String>()
            field = ArrayList<Byte>()
            fieldStarted = false
            sawAny = false
            index++
            line++
            column = 1
            rowStart = index
            rowLine = line
            fieldOffset = index
            fieldLine = line
            fieldColumn = 1
            continue
        }
        if (field.size >= options.limits.maxTextBytes) {
            throw CsvError(Problem.LimitExceeded, "field longer than ${options.limits.maxTextBytes} bytes",
                index, line, column)
        }
        field.add(byte)
        fieldStarted = true
        sawAny = true
        index++
        column++
    }
    if (quoted) {
        throw CsvError(Problem.UnterminatedQuote, "unterminated quoted field", text.size, line, column)
    }
    /* Only emit a final row when it has content: a trailing newline is not one. */
    if (sawAny || field.size > 0) {
        row.add(String.fromUtf8(field.toArray()))
        if (options.header && rows.size == 0) {
            positions.getOrThrow().add(FieldPosition(fieldOffset, fieldLine, fieldColumn))
        }
        let fieldPositions: Option<Array<FieldPosition>> = if (options.header && rows.size == 0) {
            Some(positions.getOrThrow().toArray())
        } else { None }
        rows.add(Row(row.toArray(), rowStart, rowLine, fieldPositions))
        if (rows.size > options.limits.maxItems) {
            throw CsvError(Problem.LimitExceeded, "more than ${options.limits.maxItems} rows",
                text.size, line, column)
        }
    }
    rows.toArray()
}

/**
 * 将行数组写成 CSV，按需加引号并将字段内双引号加倍。
 *
 * @param value 字段均为文本的记录行或数组行；启用标题时首行须为记录，其键决定列序。
 * @param options 输出策略，默认 Options()，带标题并用 CRLF。
 * @return 完整 CSV 文本，空行数组得到空串。
 * @throws CsvError 行或字段类型不符、列缺失或多余、行无字段或超过预算。
 */
public func render(value: Value, options!: Options = Options()): String {
    let builder = StringBuilder()
    let rows = match (value) {
        case Value.ArrayValue(array) => array.items
        case _ => throw CsvError(Problem.InvalidShape, "render expects an array of rows", 0, 1, 1)
    }
    if (rows.size == 0) { return "" }
    let headerRows: Int64 = if (options.header) { 1 } else { 0 }
    if (rows.size > options.limits.maxItems - headerRows) {
        throw CsvError(Problem.LimitExceeded, "more than ${options.limits.maxItems} rows", 0, 1, 1)
    }
    var header: Array<String> = Array<String>()
    if (options.header) {
        header = match (rows[0]) {
            case Value.Record(fields) => fields.keys
            case _ => throw CsvError(Problem.InvalidShape, "a header requires a record for the first row", 0, 1, 1)
        }
        requireUnique(header, None)
        writeRow(builder, header, options)
    }
    for (row in rows) {
        match (row) {
            case Value.Record(fields) =>
                /*
                 * Values follow the header order, and a record with a
                 * different key set is refused: emitting its own order would
                 * silently swap columns on re-parse.
                 */
                let names = if (options.header) { header } else { fields.keys }
                if (fields.size != names.size) {
                    throw CsvError(if (fields.size > names.size) { Problem.TooManyFields } else { Problem.TooFewFields },
                        "record has ${fields.size} fields but the header has ${names.size}", 0, 1, 1)
                }
                let values = ArrayList<String>()
                for (name in names) {
                    match (fields.get(name)) {
                        case Some(field) => values.add(textField(field))
                        case None => throw CsvError(Problem.TooFewFields, "record is missing ${name}", 0, 0, 0)
                    }
                }
                writeRow(builder, values.toArray(), options)
            case Value.ArrayValue(array) =>
                let items = array.items
                if (options.header && items.size != header.size) {
                    throw CsvError(if (items.size > header.size) { Problem.TooManyFields } else { Problem.TooFewFields },
                        "row has ${items.size} fields but the header has ${header.size}", 0, 1, 1)
                }
                let values = ArrayList<String>()
                for (item in items) { values.add(textField(item)) }
                writeRow(builder, values.toArray(), options)
            case _ => throw CsvError(Problem.InvalidShape, "row must be a record or array", 0, 1, 1)
        }
    }
    builder.toString()
}

private func textField(field: Value): String {
    match (field) {
        case Value.Text(text) => text
        case _ => throw CsvError(Problem.InvalidShape, "CSV fields must be text", 0, 1, 1)
    }
}

func writeRow(builder: StringBuilder, fields: Array<String>, options: Options): Unit {
    if (fields.size == 0) { throw CsvError(Problem.TooFewFields, "a CSV row needs at least one field", 0, 1, 1) }
    for (i in 0..fields.size) {
        let field = fields[i]
        if (field.size > options.limits.maxTextBytes) {
            throw CsvError(Problem.LimitExceeded, "field longer than ${options.limits.maxTextBytes} bytes", 0, 1, 1)
        }
        if (i > 0) {
            builder.append(String.fromUtf8([options.separator]))
        }
        writeField(builder, field, options.separator)
    }
    builder.append(if (options.crlf) { "\r\n" } else { "\n" })
}

func writeField(builder: StringBuilder, field: String, separator: Byte): Unit {
    var needsQuote = false
    for (i in 0..field.size) {
        let byte = field[i]
        if (byte == separator || byte == 0x22 || byte == 0x0A || byte == 0x0D) {
            needsQuote = true
            break
        }
    }
    if (!needsQuote) {
        builder.append(field)
        return
    }
    builder.append("\"")
    var runStart: Int64 = 0
    var index: Int64 = 0
    while (index < field.size) {
        if (field[index] != 0x22) {
            index++
            continue
        }
        if (index > runStart) { builder.append(field[runStart..index]) }
        builder.append("\"\"")
        index++
        runStart = index
    }
    if (index > runStart) { builder.append(field[runStart..index]) }
    builder.append("\"")
}
