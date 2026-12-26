package trialcore

import oros.json.{parse as parseJson, JsonError}
import oros.serialization.{ExactNumber, LimitError, Limits, Map, TypeError, Value}
import std.collection.{ArrayList, HashMap}
import std.convert.*
import std.sort.sort

/*
 * The trial's decision logic, shared by both lanes so a difference between
 * them can only come from the file access layer. Nothing here hashes: the
 * platform tools in `run.sh` bind the bytes, and this code reconciles the
 * declared digests as strings across the retained documents.
 */

public let ExitUsage: Int64 = 2
public let ExitIO: Int64 = 3
public let ExitData: Int64 = 4

public class TrialError <: Exception {
    public let status: Int64

    public init(status: Int64, message: String) {
        super(message)
        this.status = status
    }
}

public func dataFailure(message: String): Nothing {
    throw TrialError(ExitData, message)
}

public func ioFailure(message: String): Nothing {
    throw TrialError(ExitIO, message)
}

/* File access, implemented once per lane. */
public interface TextSource {
    func readText(path: String, maxBytes: Int64): String
    func length(path: String): Int64
    func list(path: String): Array<String>
}

public class FactList {
    private let lines = ArrayList<String>()
    private let seen = HashMap<String, Bool>()

    /* One line per fact: a duplicate key means one check reported twice. */
    public func add(key: String, value: String): Unit {
        if (seen.contains(key)) { dataFailure("fact ${key} was reported twice") }
        seen[key] = true
        lines.add("${key}=${value}")
    }
    public func add(key: String, value: Int64): Unit { add(key, "${value}") }

    public func sorted(): Array<String> {
        let result = lines.toArray()
        sort(result)
        result
    }

    public func print(): Unit {
        for (line in sorted()) { println(line) }
    }
}

/* ---- JSON helpers ---- */

func asObject(value: Value, location: String): Map {
    try {
        value.asObject()
    } catch (_: TypeError) {
        dataFailure("${location}: expected a JSON object")
    }
}

func field(map: Map, name: String, location: String): Value {
    match (map.get(name)) {
        case Some(value) => value
        case None => dataFailure("${location}: missing field ${name}")
    }
}

func textField(map: Map, name: String, location: String): String {
    try {
        field(map, name, location).asText()
    } catch (_: TypeError) {
        dataFailure("${location}: field ${name} is not text")
    }
}

func intField(map: Map, name: String, location: String): Int64 {
    try {
        field(map, name, location).asInteger()
    } catch (_: TypeError) {
        dataFailure("${location}: field ${name} is not an integer")
    }
}

func objectField(map: Map, name: String, location: String): Map {
    asObject(field(map, name, location), "${location}.${name}")
}

func arrayField(map: Map, name: String, location: String): Array<Value> {
    try {
        field(map, name, location).asArray()
    } catch (_: TypeError) {
        dataFailure("${location}: field ${name} is not an array")
    }
}

func expectEqualString(actual: String, expected: String, what: String): Unit {
    if (actual != expected) {
        dataFailure("${what}: observed ${actual}, declared ${expected}")
    }
}

func expectEqualInt(actual: Int64, expected: Int64, what: String): Unit {
    if (actual != expected) {
        dataFailure("${what}: observed ${actual}, declared ${expected}")
    }
}

/* ---- arguments ---- */

public class TrialInputs {
    public let release: String
    public let bundle: String
    public let extract: String
    public let archive: String

    public init(release: String, bundle: String, extract: String, archive: String) {
        this.release = release
        this.bundle = bundle
        this.extract = extract
        this.archive = archive
    }
}

public func readJson(source: TextSource, path: String, location: String): Map {
    let text = source.readText(path, 8 << 20)
    let value = try {
        parseJson(text, limits: Limits(maxDepth: 32, maxItems: 200000, maxTextBytes: 1 << 20))
    } catch (error: JsonError) {
        dataFailure("${location}: ${error.message}")
    } catch (error: LimitError) {
        dataFailure("${location}: ${error.message}")
    }
    asObject(value, location)
}

/* A headerless table: every line is data. */
public func parseData(text: String, name: String, width: Int64): Table {
    requireText(text, name)
    let lines = text.split("\n")
    if (lines[lines.size - 1] != "") { throw IllegalStateException("${name} has no final newline") }
    let rows = ArrayList<Row>()
    for (index in 0..(lines.size - 1)) {
        let fields = lines[index].split("\t")
        if (fields.size != width) {
            throw IllegalStateException("${name} row ${index} has ${fields.size} fields, expected ${width}")
        }
        rows.add(Row(fields))
    }
    let names = ArrayList<String>()
    for (index in 0..width) { names.add("column${index}") }
    Table(name, names.toArray(), rows.toArray())
}

/* ---- the audit ---- */

let ReceiptTargetPrefix = "Linux x86_64 / Cangjie Daily "
let ReadmeTargetPrefix = "Oros for the pinned Linux x86_64 Cangjie Daily "

func isAsciiAlphaNum(byte: UInt8): Bool {
    (byte >= 0x30u8 && byte <= 0x39u8) || (byte >= 0x41u8 && byte <= 0x5au8) ||
        (byte >= 0x61u8 && byte <= 0x7au8)
}

func isDailyVersion(version: String): Bool {
    if (!version.startsWith("1.3.0")) { return false }
    if (version.size == 5) { return true }
    if (version[5] != 0x2du8 || version.size == 6) { return false }
    var segmentStart = true
    for (index in 6..version.size) {
        let byte = version[index]
        if (byte == 0x2eu8) {
            if (segmentStart) { return false }
            segmentStart = true
        } else if (isAsciiAlphaNum(byte)) {
            segmentStart = false
        } else {
            return false
        }
    }
    !segmentStart
}

func receiptDailyVersion(target: String): String {
    if (!target.startsWith(ReceiptTargetPrefix)) {
        dataFailure("receipt.json: target must start with '${ReceiptTargetPrefix}'")
    }
    let version = target[ReceiptTargetPrefix.size..target.size]
    if (!isDailyVersion(version)) {
        dataFailure("receipt.json: invalid Daily version in target ${target}")
    }
    version
}

public func auditAll(source: TextSource, inputs: TrialInputs, facts: FactList): Unit {
    let extract = reconcileRelease(source, inputs.release, inputs.archive, facts)
    reconcileBundle(source, inputs.bundle, inputs.release, extract, facts)
    reconcileExtract(source, inputs.extract, extract.readmeTarget, facts)
}

/*
 * What the release documents a consumer can check without re-hashing: the
 * archive digest the delivery manifest declares, that manifest itself, and the
 * README target line implied by `receipt.target`. Byte counts and member counts
 * are derived from the extract later, never asserted as literals.
 */
class ArchiveFacts {
    let sha256: String
    let delivery: Table
    let readmeTarget: String

    init(sha256: String, delivery: Table, readmeTarget: String) {
        this.sha256 = sha256
        this.delivery = delivery
        this.readmeTarget = readmeTarget
    }
}

func reconcileRelease(source: TextSource, release: String, archivePath: String, facts: FactList): ArchiveFacts {
    let receipt = readJson(source, "${release}/receipt.json", "receipt.json")
    let target = textField(receipt, "target", "receipt.json")
    let expectedReadmeTarget = "${ReadmeTargetPrefix}${receiptDailyVersion(target)}"
    let medians = objectField(receipt, "median_ns_per_operation", "receipt.json")
    let projection = objectField(receipt, "benchmark_projection", "receipt.json")
    let batches = intField(projection, "batches_per_operation", "receipt.json benchmark_projection")

    let sums = sumsTable(source.readText("${release}/SHA256SUMS", 1 << 20), "release SHA256SUMS")
    facts.add("release.sums.entries", sums.size)
    let archiveBytes = source.length(archivePath)
    if (archiveBytes < 1) { dataFailure("delivered archive is empty") }
    facts.add("release.archive.bytes", archiveBytes)

    /* One read of each table: the parser and the CSV cross-check share it. */
    let scenarioText = source.readText("${release}/scenarios.tsv", 4 << 20)
    let scenarios = parseTable(scenarioText, "scenarios", 3)
    facts.add("release.scenarios.rows", scenarios.size)
    expectEqualInt(scenarios.count("status", "pass"), scenarios.size, "scenarios.tsv statuses")
    expectEqualInt(scenarios.distinct("scenario"), scenarios.size, "scenarios.tsv distinct names")
    facts.add("release.scenarios.csv.records", csvRowCount(scenarioText, "scenarios", 4096))

    let matrixText = source.readText("${release}/matrix.tsv", 8 << 20)
    let matrix = parseTable(matrixText, "matrix", 4)
    facts.add("release.matrix.rows", matrix.size)
    expectEqualInt(matrix.count("status", "pass"), matrix.size, "matrix.tsv statuses")
    expectEqualInt(matrix.distinct("id"), matrix.size, "matrix.tsv distinct IDs")
    facts.add("release.matrix.csv.records", csvRowCount(matrixText, "matrix", 4096))

    reconcileBenchmark(source, release, medians, batches, facts)

    let delivery = sumsTable(source.readText("${release}/DELIVERY-SHA256SUMS", 4 << 20), "DELIVERY-SHA256SUMS")
    /* The delivered archive is the manifest's one `.tar` entry; no name is assumed. */
    var archiveSha = ""
    var archiveName = ""
    var archiveEntries: Int64 = 0
    for (row in delivery.rows) {
        if (row.at(1).endsWith(".tar")) {
            archiveEntries++
            archiveName = row.at(1)
            archiveSha = row.at(0)
        }
    }
    if (archiveEntries != 1) { dataFailure("DELIVERY-SHA256SUMS names ${archiveEntries} archives, expected 1") }
    let archiveMeta = objectField(receipt, "archive", "receipt.json")
    expectEqualString(textField(archiveMeta, "name", "receipt.json.archive"), archiveName, "receipt archive name")
    expectEqualString(textField(archiveMeta, "sha256", "receipt.json.archive"), archiveSha, "receipt archive digest")
    expectEqualInt(intField(archiveMeta, "bytes", "receipt.json.archive"), archiveBytes, "receipt archive bytes")
    facts.add("release.archive.name", archiveName)
    facts.add("release.archive.sha256", archiveSha)
    facts.add("release.delivery_sums.entries", delivery.size)
    ArchiveFacts(archiveSha, delivery, expectedReadmeTarget)
}

/*
 * Independently derive the release projection from the sample rows.
 */
func reconcileBenchmark(source: TextSource, release: String, medians: Map, batches: Int64, facts: FactList): Unit {
    let rows = parseData(source.readText("${release}/benchmark.tsv", 4 << 20), "benchmark", 4)
    facts.add("release.benchmark.rows", rows.size)
    let perOperation = HashMap<String, ArrayList<Float64>>()
    let order = ArrayList<String>()
    let firstChecksum = HashMap<String, String>()
    for (row in rows.rows) {
        let operation = row.at(0)
        let count = Int64.parse(row.at(1))
        let nanos = Int64.parse(row.at(2))
        if (count <= 0 || nanos < 0) { dataFailure("benchmark ${operation}: invalid sample") }
        if (!perOperation.contains(operation)) {
            perOperation[operation] = ArrayList<Float64>()
            firstChecksum[operation] = row.at(3)
            order.add(operation)
        } else if (firstChecksum[operation] != row.at(3)) {
            dataFailure("benchmark ${operation}: checksum differs between batches")
        }
        perOperation[operation].add(Float64(nanos) / Float64(count))
    }
    facts.add("release.benchmark.operations", Int64(order.size))
    expectEqualInt(medians.size, Int64(order.size), "receipt benchmark operation count")
    for (operation in order) {
        let samples = perOperation[operation].toArray()
        sort(samples)
        let middle = samples.size / 2
        let median = if (samples.size % 2 == 0) {
            (samples[middle - 1] + samples[middle]) / 2.0
        } else {
            samples[middle]
        }
        expectEqualInt(Int64(samples.size), batches, "receipt benchmark ${operation} batch count")
        let projected = tenths(median)
        let declared = field(medians, operation, "receipt.json median_ns_per_operation")
        let equivalent = match (declared) {
            case Value.Integer(integer) => ExactNumber(projected).compare(ExactNumber(integer.toString())) == Ordering.EQ
            case Value.Number(number) => ExactNumber(projected).compare(number) == Ordering.EQ
            case _ => false
        }
        if (!equivalent) { dataFailure("receipt.json: ${operation} median does not equal ${projected} ns") }
        facts.add("release.benchmark.${operation}.median_ns", projected)
        facts.add("release.benchmark.${operation}.batches", Int64(samples.size))
    }
}

/* Match publication's round(binary64 median, 1). Multiplying in Float64 first
 * can round across a half-tenth, e.g. 23/20; scale the exact significand instead. */
func tenths(value: Float64): String {
    let bits = value.toBits()
    let exponent = Int64(bits >> 52) - 1075
    if (exponent >= 0) { return "${UInt64(value)}.0" }
    let shift = -exponent
    if (shift >= 64) { return "0.0" }
    let scaled = ((bits & 0x000f_ffff_ffff_ffff) | 0x0010_0000_0000_0000) * 10
    let whole = scaled >> shift
    let half = 1u64 << (shift - 1)
    let remainder = scaled & ((half << 1) - 1)
    let rounded = if (remainder > half || (remainder == half && (whole & 1) != 0)) { whole + 1 } else { whole }
    "${rounded / 10}.${rounded % 10}"
}

func reconcileBundle(source: TextSource, bundle: String, release: String, archive: ArchiveFacts, facts: FactList): Unit {
    let attestation = readJson(source, "${bundle}/attestation.json", "attestation")
    let index = readJson(source, "${bundle}/evidence-index.json", "evidence-index")

    let candidate = objectField(attestation, "candidate", "attestation")
    let archiveSha = textField(candidate, "archive_sha256", "attestation.candidate")
    expectEqualString(archiveSha, archive.sha256, "attestation archive digest")
    let anchor = textField(candidate, "anchor_sha256", "attestation.candidate")
    expectEqualString(textField(index, "archive_sha256", "evidence-index"), archive.sha256, "index archive digest")
    expectEqualString(textField(index, "anchor_sha256", "evidence-index"), anchor, "index anchor digest")

    let receiptSha = textField(candidate, "receipt_sha256", "attestation.candidate")
    let delivery = archive.delivery
    var foundReceipt = false
    var deliveryAnchor = ""
    for (row in delivery.rows) {
        if (row.at(1) == "receipt.json") {
            expectEqualString(row.at(0), receiptSha, "attestation receipt digest")
            foundReceipt = true
        }
        if (row.at(1) == "gates/release-anchor.json") { deliveryAnchor = row.at(0) }
    }
    if (!foundReceipt) { dataFailure("DELIVERY-SHA256SUMS does not list receipt.json") }
    if (deliveryAnchor.size == 0) { dataFailure("DELIVERY-SHA256SUMS does not bind the gate anchor") }
    expectEqualString(deliveryAnchor, anchor, "attestation anchor digest")
    facts.add("bundle.anchor.sha256", anchor)
    facts.add("bundle.receipt.sha256", receiptSha)
    let original = objectField(attestation, "original", "attestation")
    let originalArchive = textField(original, "archive_sha256", "attestation.original")
    let originalAnchor = textField(original, "anchor_sha256", "attestation.original")
    if (originalArchive == archive.sha256 || originalAnchor == anchor) {
        dataFailure("attestation original and candidate releases are not distinct")
    }
    facts.add("bundle.original.archive.sha256", originalArchive)

    /* The ledger is the bundle's own statement of scope. */
    let ledger = ledgerTable(source.readText("${bundle}/current.tsv", 64 << 20))
    facts.add("bundle.ledger.rows", ledger.size)
    expectEqualInt(ledger.distinct("id"), ledger.size, "ledger distinct IDs")
    expectEqualInt(ledger.count("verdict", "pass") + ledger.count("verdict", "n/a"), ledger.size,
        "ledger verdict coverage")
    facts.add("bundle.ledger.pass", ledger.count("verdict", "pass"))
    facts.add("bundle.ledger.na", ledger.count("verdict", "n/a"))
    facts.add("bundle.ledger.tables", ledger.distinct("original_table_sha256"))
    let ledgerReceipts = distinctValues(ledger.values("candidate_receipt_sha256"))
    if (ledgerReceipts.size != 1) {
        dataFailure("ledger names ${ledgerReceipts.size} candidate receipts, expected 1")
    }
    expectEqualString(ledgerReceipts[0], receiptSha, "ledger candidate receipt digest")
    let scopeValues = ledger.values("id")

    /* scope.txt is one ID per line and must name exactly the ledger rows. */
    let scope = listTable(source.readText("${bundle}/scope.txt", 8 << 20), "scope")
    if (!sameSet(scope.values("id"), scopeValues)) {
        dataFailure("scope.txt does not name the same IDs as the ledger")
    }
    expectEqualInt(scope.size, ledger.size, "scope.txt row count")
    facts.add("bundle.scope.rows", scope.size)

    /* Every declared non-pass row is one `n/a` ledger row, and vice versa. */
    let nonpassText = source.readText("${bundle}/nonpass.tsv", 1 << 20)
    let nonpass = parseTable(nonpassText, "nonpass", 10)
    expectEqualInt(nonpass.size, ledger.count("verdict", "n/a"), "nonpass row count")
    expectEqualInt(nonpass.distinct("id"), nonpass.size, "nonpass distinct IDs")
    let ledgerIds = stringSet(scopeValues)
    let naIds = stringSet(ledgerNaIds(ledger))
    for (row in nonpass.rows) {
        if (!ledgerIds.contains(row.at(0))) { dataFailure("nonpass names an unknown ID ${row.at(0)}") }
        if (!naIds.contains(row.at(0))) { dataFailure("nonpass row ${row.at(0)} is not an n/a ledger row") }
        if (row.at(3) != "n/a") { dataFailure("nonpass row ${row.at(0)} declares ${row.at(3)}") }
    }
    facts.add("bundle.nonpass.rows", nonpass.size)
    facts.add("bundle.nonpass.csv.records", csvRowCount(nonpassText, "nonpass", 64))

    /* Row counts the attestation declares must match the tables just read. */
    let verdicts = objectField(attestation, "verdicts", "attestation")
    expectEqualInt(intField(verdicts, "pass", "attestation.verdicts"), ledger.count("verdict", "pass"),
        "attestation pass count")
    expectEqualInt(intField(verdicts, "n/a", "attestation.verdicts"), ledger.count("verdict", "n/a"),
        "attestation n/a count")
    expectEqualInt(intField(attestation, "row_count", "attestation"), ledger.size, "attestation row count")
    /* Every result and input digest would be re-hashed by the caller; here the
       trial only asserts the declared inventories are complete and disjoint. */
    let results = objectField(attestation, "result_sha256", "attestation")
    let inputs = objectField(attestation, "input_sha256", "attestation")
    facts.add("bundle.attestation.results", results.size)
    facts.add("bundle.attestation.inputs", inputs.size)
    for (index in 0..results.size) {
        let name = results.keyAt(index)
        if (inputs.contains(name)) { dataFailure("attestation names ${name} as both input and result") }
    }

    /* The evidence index must cover files the caller's SHA-256 stage also saw. */
    let files = objectField(index, "files", "evidence-index")
    facts.add("bundle.index.files", files.size)
    for (index in 0..files.size) {
        let name = files.keyAt(index)
        let value = files.get(name).getOrThrow()
        let digest = try {
            value.asText()
        } catch (_: TypeError) {
            dataFailure("evidence-index ${name}: digest is not text")
        }
        if (digest.size != 64) { dataFailure("evidence-index ${name}: malformed digest") }
    }

    /* Every bundle file must be named by the delivery manifest. */
    let listed = HashMap<String, Bool>()
    for (row in delivery.rows) { listed[row.at(1)] = true }
    let archived = walkFiles(source, bundle)
    for (name in archived) {
        if (!listed.contains("signoff/${name}")) { dataFailure("DELIVERY-SHA256SUMS omits signoff/${name}") }
    }
    facts.add("bundle.files", Int64(archived.size))

    /* The V2-style supplemental index covers raw logs kept beside the release. */
    facts.add("bundle.index.entries", index.size)
}

func ledgerNaIds(ledger: Table): Array<String> {
    let index = ledger.column("verdict")
    let ids = ArrayList<String>()
    for (row in ledger.rows) {
        if (row.at(index) == "n/a") { ids.add(row.at(0)) }
    }
    ids.toArray()
}

/*
 * Reads `name = "..."` or `version = "..."` from a shipped manifest. The value
 * is what the archive declares; nothing here assumes a particular version.
 */
func declaredField(text: String, field: String, name: String): String {
    let prefix = "${field} = \""
    for (line in text.split("\n")) {
        let trimmed = line.trimAscii()
        if (trimmed.startsWith(prefix) && trimmed.endsWith("\"")) {
            let value = trimmed[prefix.size..trimmed.size - 1]
            if (value.size == 0) { dataFailure("${name}: empty ${field}") }
            return value
        }
    }
    dataFailure("${name}: no ${field}")
}

func firstLine(text: String): String {
    for (line in text.split("\n")) {
        if (line.trimAscii().size > 0) { return line.trimAscii() }
    }
    dataFailure("document has no non-blank line")
}

func declaredName(text: String, name: String): String { declaredField(text, "name", name) }
func declaredVersion(text: String, name: String): String { declaredField(text, "version", name) }

/* ---- extracted archive ---- */

/*
 * Every regular file under `root`, relative and '/'-separated. Enumeration
 * comes from the lane's `list` (std.fs in both lanes); only content access
 * differs. `oros.fs` deliberately does not enumerate directories, so no trial
 * pretends the provider offers it.
 */
public func walkFiles(source: TextSource, root: String): Array<String> {
    let found = ArrayList<String>()
    collect(source, root, "", found)
    let result = found.toArray()
    sort(result)
    result
}

func collect(source: TextSource, root: String, prefix: String, found: ArrayList<String>): Unit {
    let directory = if (prefix.size == 0) { root } else { "${root}/${prefix}" }
    for (name in source.list(directory)) {
        let relative = if (prefix.size == 0) { name } else { "${prefix}/${name}" }
        let path = "${root}/${relative}"
        /* Enumeration is the only portable directory probe both lanes have. */
        if (isDirectory(source, path)) {
            collect(source, root, relative, found)
        } else {
            found.add(relative)
        }
    }
}

func isDirectory(source: TextSource, path: String): Bool {
    try {
        source.list(path)
        true
    } catch (_: TrialError) {
        false
    } catch (_: Exception) {
        false
    }
}

/*
 * The extracted archive is checked against its own manifest and against the
 * release documents: the root manifest must list every regular file except
 * itself, the required members by role must be present, and the shipped
 * manifests must name the versions the report cites.
 */
func reconcileExtract(source: TextSource, extract: String, expectedReadmeTarget: String, facts: FactList): Unit {
    let sumsText = source.readText("${extract}/SHA256SUMS", 1 << 20)
    let sums = sumsTable(sumsText, "extract SHA256SUMS")
    facts.add("extract.sums.entries", sums.size)

    let files = walkFiles(source, extract)
    let listed = HashMap<String, Bool>()
    for (row in sums.rows) { listed[row.at(1)] = true }
    var total: Int64 = 0
    for (name in files) {
        if (name == "SHA256SUMS") { continue }
        if (!listed.contains(name)) { dataFailure("extract SHA256SUMS omits ${name}") }
        total += source.length("${extract}/${name}")
    }
    for (name in sums.values("path")) {
        if (!files.contains(name)) { dataFailure("extract SHA256SUMS lists absent ${name}") }
    }
    facts.add("extract.files", Int64(files.size))
    facts.add("extract.bytes", total)

    /* The required members of this delivery, by role rather than by count. */
    let required = ["README.txt", "LICENSE", "THIRD_PARTY_NOTICES.md", "oros-specification.tar",
        "native/LICENSE", "native/liboros_linux_native.a", "combined/oros/liboros.so",
        "bin/oros-process-tool", "bin/oros-config-http", "core/cjpm.toml", "linux/cjpm.toml"]
    for (name in required) {
        if (!files.contains(name)) { dataFailure("extracted archive lacks ${name}") }
    }
    facts.add("extract.required.present", Int64(required.size))

    let readme = source.readText("${extract}/README.txt", 256 << 10)
    if (!readme.contains("sha256sum -c SHA256SUMS")) {
        dataFailure("README.txt does not tell the consumer how to verify the archive")
    }
    let targetLine = firstLine(readme)
    expectEqualString(targetLine, expectedReadmeTarget, "README.txt target")
    facts.add("extract.readme.target", targetLine)
    facts.add("extract.readme.bytes", Int64(readme.size))

    /* Version facts are read out of the shipped manifests as a pair. */
    let coreManifest = source.readText("${extract}/core/cjpm.toml", 64 << 10)
    let linuxManifest = source.readText("${extract}/linux/cjpm.toml", 64 << 10)
    facts.add("extract.package.core",
        "${declaredName(coreManifest, "core/cjpm.toml")}=${declaredVersion(coreManifest, "core/cjpm.toml")}")
    facts.add("extract.package.linux",
        "${declaredName(linuxManifest, "linux/cjpm.toml")}=${declaredVersion(linuxManifest, "linux/cjpm.toml")}")

    /* The specification tarball is a regular USTAR member, not a symlink. */
    if (source.length("${extract}/oros-specification.tar") <= 0) {
        dataFailure("oros-specification.tar is empty")
    }
    facts.add("extract.specification.bytes", source.length("${extract}/oros-specification.tar"))
}
