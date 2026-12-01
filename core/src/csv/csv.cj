package oros.csv

import oros.serialization.{Limits, Map, Value}
import std.collection.ArrayList

/*
 * RFC 4180 CSV over the shared value tree. Fields are always text: a CSV
 * reader that guesses numbers cannot round-trip `007` or `1e3`, so typing is
 * the caller's explicit job.
 */

/* Why a document was rejected, kept separate from where. */
public enum Problem {
    | UnterminatedQuote
    | StrayQuote
    | TooManyFields
    | TooFewFields
    | LimitExceeded
    | InvalidUtf8
}

public class CsvError <: Exception {
    public let problem: Problem
    public let offset: Int64
    public let line: Int64
    public let column: Int64

    public init(problem: Problem, message: String, offset: Int64, line: Int64, column: Int64) {
        super("${message} at ${line}:${column}")
        this.problem = problem
        this.offset = offset
        this.line = line
        this.column = column
    }
}

/*
 * Parsing and rendering policy. `crlf` chooses the rendered terminator:
 * RFC 4180 prefers CRLF, but a caller comparing against LF-separated input
 * must be able to say so instead of discovering the difference at round trip.
 */
public struct Options {
    public let separator: Byte
    public let header: Bool
    public let limits: Limits
    public let crlf: Bool

    public init(separator!: Byte = 0x2C, header!: Bool = true, limits!: Limits = Limits(),
        crlf!: Bool = true) {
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

public func parse(text: String, options!: Options = Options()): Value {
    let parsed = readRows(text, options)
    let rows = ArrayList<Array<String>>()
    for (row in parsed) { rows.add(row.fields) }
    let starts = parsed
    let map = Map()
    if (rows.size == 0) { return Value.ArrayValue(Array<Value>()) }
    if (!options.header) {
        let items = ArrayList<Value>()
        for (row in rows) { items.add(rowValue(row)) }
        return Value.ArrayValue(items.toArray())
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
    Value.ArrayValue(records.toArray())
}

/* A record model has one slot per name, so duplicates must fail loudly. */
func requireUnique(names: Array<String>, positions: Option<Array<FieldPosition>>): Unit {
    for (i in 0..names.size) {
        for (j in i + 1..names.size) {
            if (names[i] == names[j]) {
                let position = match (positions) {
                    case Some(values) => if (j < values.size) { values[j] } else { FieldPosition(0, 1, 1) }
                    case None => FieldPosition(0, 1, 1)
                }
                throw CsvError(Problem.TooManyFields, "duplicate column name ${names[i]}",
                    position.offset, position.line, position.column)
            }
        }
    }
}

func rowValue(row: Array<String>): Value {
    let items = ArrayList<Value>()
    for (field in row) { items.add(Value.Text(field)) }
    Value.ArrayValue(items.toArray())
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

/*
 * Renders records back to text. Fields that need quoting are quoted; a field
 * containing CR or LF is quoted too, so the line structure survives a round
 * trip even on platforms that would otherwise split it.
 */
public func render(value: Value, options!: Options = Options()): String {
    let builder = StringBuilder()
    let rows = match (value) {
        case Value.ArrayValue(items) => items
        case _ => throw CsvError(Problem.InvalidUtf8, "render expects an array of records", 0, 1, 1)
    }
    if (rows.size == 0) { return "" }
    var header: Array<String> = Array<String>()
    if (options.header) {
        header = match (rows[0]) {
            case Value.Record(fields) => fields.keys
            case _ => throw CsvError(Problem.InvalidUtf8, "header row must be a record", 0, 1, 1)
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
                    throw CsvError(Problem.TooFewFields, "record has ${fields.size} fields but the header has ${names.size}",
                        0, 0, 0)
                }
                let values = ArrayList<String>()
                for (name in names) {
                    match (fields.get(name)) {
                        case Some(field) => values.add(field.asText())
                        case None => throw CsvError(Problem.TooFewFields, "record is missing ${name}", 0, 0, 0)
                    }
                }
                writeRow(builder, values.toArray(), options)
            case Value.ArrayValue(items) =>
                let values = ArrayList<String>()
                for (item in items) { values.add(item.asText()) }
                writeRow(builder, values.toArray(), options)
            case _ => throw CsvError(Problem.InvalidUtf8, "row must be a record or array", 0, 1, 1)
        }
    }
    builder.toString()
}

func writeRow(builder: StringBuilder, fields: Array<String>, options: Options): Unit {
    for (i in 0..fields.size) {
        if (i > 0) {
            builder.append(String.fromUtf8([options.separator]))
        }
        writeField(builder, fields[i], options.separator)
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
