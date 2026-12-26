package trialcore

import oros.csv.{CsvError, Options as CsvOptions, Problem, parse as parseCsv}
import oros.serialization.{Limits, Value}
import std.collection.{ArrayList, HashMap}

/*
 * Retained tables are tab-separated. Some evidence cells carry a bare `"` from
 * a quoted source line, so RFC 4180 parsing cannot apply to the whole ledger.
 * The trial splits on the declared width and requires a uniform field count;
 * `oros.csv` is used on the tables it can accept, and `csvRejectsBareQuote`
 * pins that documented boundary instead of hiding it.
 */

public class Row {
    public let fields: Array<String>

    init(fields: Array<String>) { this.fields = fields }

    public func at(index: Int64): String { this.fields[index] }
}

public class Table {
    public let name: String
    public let header: Array<String>
    public let rows: Array<Row>

    init(name: String, header: Array<String>, rows: Array<Row>) {
        this.name = name
        this.header = header
        this.rows = rows
    }

    public prop size: Int64 { get() { rows.size } }

    public func column(header: String): Int64 {
        for (i in 0..this.header.size) {
            if (this.header[i] == header) { return i }
        }
        throw IllegalStateException("table ${name} has no column ${header}")
    }

    public func count(header: String, value: String): Int64 {
        let index = column(header)
        var found: Int64 = 0
        for (row in rows) {
            if (row.at(index) == value) { found++ }
        }
        found
    }

    public func values(header: String): Array<String> {
        let index = column(header)
        let seen = ArrayList<String>()
        for (row in rows) { seen.add(row.at(index)) }
        seen.toArray()
    }

    public func distinct(header: String): Int64 {
        column(header)
        distinctValues(values(header)).size
    }
}

public func distinctValues(values: Array<String>): Array<String> {
    let seen = HashMap<String, Bool>()
    let order = ArrayList<String>()
    for (value in values) {
        if (!seen.contains(value)) {
            seen[value] = true
            order.add(value)
        }
    }
    order.toArray()
}

/* Rejects the retention defects that would otherwise change the row count. */
public func requireText(text: String, name: String): String {
    if (text.size == 0) { throw IllegalStateException("${name} is empty") }
    if (text.contains("\u{0}")) { throw IllegalStateException("${name} contains a NUL byte") }
    if (text.contains("\r")) { throw IllegalStateException("${name} contains a CR byte") }
    if (!text.endsWith("\n")) { throw IllegalStateException("${name} does not end with a newline") }
    text
}

public func parseTable(text: String, name: String, width: Int64): Table {
    requireText(text, name)
    let lines = text.split("\n")
    /* A trailing newline yields one empty piece; anything else is a defect. */
    if (lines[lines.size - 1] != "") { throw IllegalStateException("${name} has no final newline") }
    let body = lines.size - 1
    if (body < 1) { throw IllegalStateException("${name} has no header") }
    let header = lines[0].split("\t")
    if (header.size != width) {
        throw IllegalStateException("${name} header has ${header.size} fields, expected ${width}")
    }
    let known = HashMap<String, Bool>()
    for (field in header) {
        if (field.size == 0) { throw IllegalStateException("${name} has an empty header field") }
        if (known.contains(field)) { throw IllegalStateException("${name} repeats header ${field}") }
        known[field] = true
    }
    let rows = ArrayList<Row>()
    for (index in 1..body) {
        let fields = lines[index].split("\t")
        if (fields.size != width) {
            throw IllegalStateException("${name} row ${index} has ${fields.size} fields, expected ${width}")
        }
        rows.add(Row(fields))
    }
    Table(name, header, rows.toArray())
}

/* Applies `oros.csv` to a table it can accept, and walks the parsed value. */
public func csvRowCount(text: String, name: String, maxItems: Int64): Int64 {
    let options = CsvOptions(separator: 0x09u8, header: true,
        limits: Limits(maxItems: maxItems, maxTextBytes: 1 << 20), crlf: false)
    let value = parseCsv(text, options: options)
    let rows = value.asArray()
    if (rows.size == 0) { throw IllegalStateException("${name}: csv produced no rows") }
    rows.size
}

/*
 * The ledger's evidence cells contain a quote after the field started, so the
 * CSV reader must report `StrayQuote` rather than reinterpret the tail.
 */
public func csvRejectsBareQuote(text: String): Bool {
    try {
        let options = CsvOptions(separator: 0x09u8, header: true,
            limits: Limits(maxItems: 4096, maxTextBytes: 1 << 20), crlf: false)
        parseCsv(text, options: options)
        false
    } catch (error: CsvError) {
        match (error.problem) {
            case Problem.StrayQuote => true
            case _ => false
        }
    }
}

/* The pinned field order of the retained obligation ledger. */
public let LedgerFields: Array<String> = ["id", "source", "implementation", "assertion", "evidence",
    "verdict", "scope", "original_table_sha256", "candidate_receipt_sha256"]

public func ledgerTable(text: String): Table {
    let table = parseTable(text, "ledger", Int64(LedgerFields.size))
    for (index in 0..LedgerFields.size) {
        if (table.header[index] != LedgerFields[index]) {
            throw IllegalStateException("ledger column ${index} is ${table.header[index]}, expected ${LedgerFields[index]}")
        }
    }
    table
}

/* A two-column `digest  name` manifest, as written by sha256sum. */
public func sumsTable(text: String, name: String): Table {
    requireText(text, name)
    let lines = text.split("\n")
    let rows = ArrayList<Row>()
    for (index in 0..(lines.size - 1)) {
        let line = lines[index]
        if (line.size < 68 || line[64] != 0x20u8 || line[65] != 0x20u8) {
            throw IllegalStateException("${name} line ${index + 1} is not '<64 hex>  <name>'")
        }
        let digest = line[0..64]
        if (!isLowerCaseHex(digest)) {
            throw IllegalStateException("${name} line ${index + 1} has a non-hex digest")
        }
        let file = line[66..line.size]
        if (file.size == 0 || file.startsWith("/") || file.contains("..")) {
            throw IllegalStateException("${name} line ${index + 1} has an unsafe name")
        }
        rows.add(Row([digest, file]))
    }
    Table(name, ["sha256", "path"], rows.toArray())
}

public func isLowerCaseHex(text: String): Bool {
    if (text.size != 64) { return false }
    for (i in 0..text.size) {
        let c = text[i]
        let digit = (c >= 0x30u8 && c <= 0x39u8) || (c >= 0x61u8 && c <= 0x66u8)
        if (!digit) { return false }
    }
    true
}

/* One ID per line, as in `scope.txt`: no blank lines, no padding. */
public func listTable(text: String, name: String): Table {
    requireText(text, name)
    let lines = text.split("\n")
    let rows = ArrayList<Row>()
    for (index in 0..(lines.size - 1)) {
        let line = lines[index]
        if (line.size == 0) { throw IllegalStateException("${name} line ${index + 1} is blank") }
        rows.add(Row([line]))
    }
    Table(name, ["id"], rows.toArray())
}

public func stringSet(values: Array<String>): HashMap<String, Bool> {
    let set = HashMap<String, Bool>()
    for (value in values) { set[value] = true }
    set
}

public func sameSet(left: Array<String>, right: Array<String>): Bool {
    let a = stringSet(left)
    let b = stringSet(right)
    if (a.size != b.size) { return false }
    for ((key, _) in a) {
        if (!b.contains(key)) { return false }
    }
    true
}
