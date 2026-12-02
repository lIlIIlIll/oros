package oros.net

import oros.bytes.{ByteBuffer, ByteView}
import std.collection.ArrayList

/*
 * Bounded DNS wire codec adapted from Wirestack `src/net/dns_wire.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.net`; Wirestack's resolver error type
 * is replaced by the local `DnsWireError`, so this codec has no resolution
 * dependency; parsing accepts a `ByteView` or a standard `Array<Byte>` and never
 * copies the message, encoding returns an owned `Array<Byte>`; one scratch
 * buffer expands names instead of joining per-label strings, and each RDATA
 * leaves the message in exactly one copy. The wire format, canonical ASCII name
 * profile, compression rules, section ordering and parser bounds are unchanged.
 *
 * Nothing here resolves or transmits: it is the byte codec a resolver policy
 * will stand on.
 */

private const DnsHeaderBytes: Int64 = 12
private const DnsClassInternet: Int64 = 1

/* Why a DNS wire value was rejected. */
public enum DnsWireProblem {
    /* The bytes are not a well-formed message within the declared bounds. */
    | Malformed
    /* A caller-supplied name or record type cannot be encoded. */
    | InvalidName
}

/* Raised by the DNS wire codec; `problem` separates bad bytes from bad input. */
public class DnsWireError <: Exception {
    public let problem: DnsWireProblem

    public init(problem: DnsWireProblem, message: String) {
        super(message)
        this.problem = problem
    }
}

/* Resource-record types decoded by the bounded wire parser. */
public enum DnsRecordType {
    /* IPv4 address record (type 1). */
    | A
    /* IPv6 address record (type 28). */
    | AAAA
    /* Canonical-name record (type 5). */
    | CNAME
    /* Service-location record (type 33). */
    | SRV
    /* Length-prefixed binary text record (type 16). */
    | TXT
    /* Mail-exchange record (type 15). */
    | MX
    /* Reverse-pointer record (type 12). */
    | PTR
    /* Start-of-authority record (type 6). */
    | SOA
    /* An otherwise well-formed record whose numeric type is not decoded. */
    | Unknown(Int64)
}

/* One validated DNS question in canonical lowercase ASCII form. */
public struct DnsQuestion {
    /* Canonical name; the root is represented as `.`. */
    public let name: String
    /* Requested resource-record type. */
    public let recordType: DnsRecordType
    /* Numeric DNS class, normally IN (1). */
    public let recordClass: UInt16

    internal init(name: String, recordType: DnsRecordType, recordClass: UInt16) {
        this.name = name
        this.recordType = recordType
        this.recordClass = recordClass
    }
}

/* One validated DNS resource record with owned RDATA. */
public struct DnsRecord {
    /* Canonical owner name; the root is represented as `.`. */
    public let name: String
    /* Resource-record type. */
    public let recordType: DnsRecordType
    /* Numeric DNS class, normally IN (1). */
    public let recordClass: UInt16
    /* Record time-to-live in seconds. */
    public let ttl: UInt32
    /* Canonical CNAME, PTR, MX, or SRV target when that record has one. */
    public let targetName: ?String
    /* RFC 2308 negative-caching minimum from an SOA record, when present. */
    public let soaMinimum: ?UInt32
    private let ownedData: Array<Byte>

    /*
     * `data` is taken over, not copied: the parser passes an array it just
     * built from the message, so RDATA reaches the record in one copy and the
     * record never aliases the parsed message or a caller's buffer.
     */
    internal init(
        name: String,
        recordType: DnsRecordType,
        recordClass: UInt16,
        ttl: UInt32,
        data: Array<Byte>,
        targetName!: ?String = None<String>,
        soaMinimum!: ?UInt32 = None<UInt32>
    ) {
        this.name = name
        this.recordType = recordType
        this.recordClass = recordClass
        this.ttl = ttl
        this.ownedData = data
        this.targetName = targetName
        this.soaMinimum = soaMinimum
    }

    /* Returns a defensive copy of the exact wire RDATA. */
    public func data(): Array<Byte> { ownedData.clone() }
}

/* Header and ordered sections from one validated DNS message. */
public struct DnsMessageSummary {
    /* Transaction identifier from the DNS header. */
    public let transactionId: UInt16
    /* Whether the QR response bit is set. */
    public let isResponse: Bool
    /* Numeric four-bit DNS opcode. */
    public let opcode: Int64
    /* Number of answer records declared by the header. */
    public let answerCount: Int64
    /* Whether the TC truncation bit is set. */
    public let truncated: Bool
    /* Numeric four-bit DNS response code. */
    public let responseCode: Int64
    /* Number of question entries declared by the header. */
    public let questionCount: Int64
    /* Number of authority records declared by the header. */
    public let authorityCount: Int64
    /* Number of additional records declared by the header. */
    public let additionalCount: Int64
    /* Validated question entries owned by this summary. */
    public let questions: Array<DnsQuestion>
    /*
     * Validated records owned by this summary, ordered as answers, then
     * authorities, then additionals.
     */
    public let records: Array<DnsRecord>

    /*
     * Creates a complete, internally consistent summary. Each section count and
     * the combined record count must fit 16 bits, and the owned sections must
     * match the declared counts; validation precedes copying the arrays.
     */
    public init(
        transactionId: UInt16,
        answerCount: Int64,
        truncated: Bool,
        isResponse!: Bool = true,
        opcode!: Int64 = 0,
        responseCode!: Int64 = 0,
        questionCount!: Int64 = 0,
        authorityCount!: Int64 = 0,
        additionalCount!: Int64 = 0,
        questions!: Array<DnsQuestion> = Array<DnsQuestion>(),
        records!: Array<DnsRecord> = Array<DnsRecord>()
    ) {
        validateSummaryCounts(
            answerCount, questionCount, authorityCount, additionalCount,
            opcode, responseCode, questions.size, records.size, false
        )
        this.transactionId = transactionId
        this.isResponse = isResponse
        this.opcode = opcode
        this.answerCount = answerCount
        this.truncated = truncated
        this.responseCode = responseCode
        this.questionCount = questionCount
        this.authorityCount = authorityCount
        this.additionalCount = additionalCount
        this.questions = questions.clone()
        this.records = records.clone()
    }

    /*
     * Parser path: both arrays are freshly built and handed over without a
     * second copy. `headerOnly` admits an envelope result whose record counts
     * keep their wire values while no record is owned.
     */
    internal init(
        transactionId: UInt16,
        answerCount: Int64,
        truncated: Bool,
        isResponse: Bool,
        opcode: Int64,
        responseCode: Int64,
        questionCount: Int64,
        authorityCount: Int64,
        additionalCount: Int64,
        questions: Array<DnsQuestion>,
        records: Array<DnsRecord>,
        headerOnly: Bool
    ) {
        validateSummaryCounts(
            answerCount, questionCount, authorityCount, additionalCount,
            opcode, responseCode, questions.size, records.size, headerOnly
        )
        this.transactionId = transactionId
        this.isResponse = isResponse
        this.opcode = opcode
        this.answerCount = answerCount
        this.truncated = truncated
        this.responseCode = responseCode
        this.questionCount = questionCount
        this.authorityCount = authorityCount
        this.additionalCount = additionalCount
        this.questions = questions
        this.records = records
    }
}

/* Explicit work and allocation limits for hostile DNS messages. */
public struct DnsParserLimits {
    /* Maximum accepted DNS message size in bytes. */
    public let maximumMessageBytes: Int64
    /* Maximum expanded presentation-form name size in ASCII bytes. */
    public let maximumNameBytes: Int64
    /* Maximum compression-pointer hops while expanding one name. */
    public let maximumIndirections: Int64
    /* Maximum combined answer, authority, and additional record count. */
    public let maximumRecords: Int64
    /* Maximum question count. */
    public let maximumQuestions: Int64

    public init(
        maximumMessageBytes!: Int64 = 65535,
        maximumNameBytes!: Int64 = 253,
        maximumIndirections!: Int64 = 32,
        maximumRecords!: Int64 = 1024,
        maximumQuestions!: Int64 = 16
    ) {
        if (maximumMessageBytes < DnsHeaderBytes || maximumMessageBytes > 65535 ||
            maximumNameBytes <= 0 || maximumNameBytes > 253 ||
            maximumIndirections <= 0 || maximumIndirections > 128 ||
            maximumRecords <= 0 || maximumRecords > 65535 ||
            maximumQuestions <= 0 || maximumQuestions > 65535) {
            throw IllegalArgumentException("DNS parser limits are outside the bounded range")
        }
        this.maximumMessageBytes = maximumMessageBytes
        this.maximumNameBytes = maximumNameBytes
        this.maximumIndirections = maximumIndirections
        this.maximumRecords = maximumRecords
        this.maximumQuestions = maximumQuestions
    }
}

/*
 * Parses all declared sections and rejects truncation or trailing bytes.
 *
 * DNS names use this codec's canonical ASCII profile: labels contain only
 * letters, digits, hyphen, or underscore; a label may start or end with an
 * underscore but not a hyphen. ASCII letters are lowercased, and the root is
 * represented as `.`. Arbitrary binary content remains available in TXT and
 * unknown-record RDATA rather than being decoded as a name.
 */
public func dnsParse(message: ByteView, limits!: DnsParserLimits = DnsParserLimits()): DnsMessageSummary {
    let reader = DnsReader(message, limits)
    let header = reader.header()
    let (questions, afterQuestions) = reader.questions(DnsHeaderBytes, header.questionCount)
    var offset = afterQuestions
    let records = ArrayList<DnsRecord>()
    for (_ in 0..header.recordCount) {
        let (record, next) = reader.resourceRecord(offset)
        records.add(record)
        offset = next
    }
    if (offset != message.size) {
        dnsMalformed("DNS message contains bytes outside its declared sections")
    }
    DnsMessageSummary(
        header.transactionId,
        header.answerCount,
        header.truncated,
        header.isResponse,
        header.opcode,
        header.responseCode,
        header.questionCount,
        header.authorityCount,
        header.additionalCount,
        questions,
        records.toArray(),
        false
    )
}

/* Standard-array entry point: the array is viewed in place, never copied. */
public func dnsParse(message: Array<Byte>, limits!: DnsParserLimits = DnsParserLimits()): DnsMessageSummary {
    dnsParse(ByteView(message), limits: limits)
}

/*
 * Parses a bounded DNS response header and all questions without reading RRs.
 *
 * The envelope parser requires QR and validates every question. It
 * deliberately leaves `records` empty even when record counts are non-zero, so
 * a TC response's identity can be checked before an incomplete RR body is
 * retried over TCP. The complete parser remains strict.
 */
public func dnsParseResponseEnvelope(
    message: ByteView,
    limits!: DnsParserLimits = DnsParserLimits()
): DnsMessageSummary {
    let reader = DnsReader(message, limits)
    let header = reader.header()
    if (!header.isResponse) { dnsMalformed("DNS response envelope is missing the QR bit") }
    let (questions, _) = reader.questions(DnsHeaderBytes, header.questionCount)
    DnsMessageSummary(
        header.transactionId,
        header.answerCount,
        header.truncated,
        header.isResponse,
        header.opcode,
        header.responseCode,
        header.questionCount,
        header.authorityCount,
        header.additionalCount,
        questions,
        Array<DnsRecord>(),
        true
    )
}

/* Standard-array entry point: the array is viewed in place, never copied. */
public func dnsParseResponseEnvelope(
    message: Array<Byte>,
    limits!: DnsParserLimits = DnsParserLimits()
): DnsMessageSummary {
    dnsParseResponseEnvelope(ByteView(message), limits: limits)
}

/*
 * Canonicalizes and validates a name for DNS question identity.
 *
 * The accepted profile is ASCII letters, digits, hyphen, and underscore.
 * Hyphen cannot be the first or last label byte; underscore may be, allowing
 * service labels such as `_https._tcp.example`. One trailing root dot is
 * removed, ASCII letters are lowercased, and the root remains `.`.
 */
public func dnsCanonicalName(name: String): String {
    if (name == ".") { return "." }
    if (name.isEmpty()) { dnsInvalidName("DNS name must not be empty") }
    var end = name.size
    if (name[end - 1] == 0x2Eu8) { end -= 1 }
    if (end <= 0 || end > 253) { dnsInvalidName("DNS name length is outside the supported ASCII profile") }
    /*
     * Canonical form keeps the label boundaries, so it is the input with each
     * label lowercased and the trailing root dot dropped. Building that byte
     * array directly avoids a per-label string and a concatenation per label.
     */
    let canonical = Array<Byte>(end, repeat: 0u8)
    var labelStart: Int64 = 0
    var index: Int64 = 0
    while (index <= end) {
        if (index == end || name[index] == 0x2Eu8) {
            let length = index - labelStart
            if (length <= 0 || length > 63) { dnsInvalidName("DNS label length is outside the supported range") }
            for (offset in 0..length) {
                let value = name[labelStart + offset]
                if (!dnsAsciiLabelByte(value)) {
                    dnsInvalidName("DNS name contains a non-ASCII or unsupported label byte")
                }
                canonical[labelStart + offset] = dnsAsciiLower(value)
            }
            if (!dnsAsciiLabelEdge(canonical[labelStart]) ||
                !dnsAsciiLabelEdge(canonical[index - 1])) {
                dnsInvalidName("DNS label may not start or end with a hyphen")
            }
            if (index < end) { canonical[index] = 0x2Eu8 }
            labelStart = index + 1
        }
        index++
    }
    String.fromUtf8(canonical)
}

/* Encodes one recursion-desired IN-class DNS query with exactly one question. */
public func dnsEncodeQuery(name: String, recordType: DnsRecordType, id: UInt16): Array<Byte> {
    let canonical = dnsCanonicalName(name)
    let typeCode = dnsTypeCode(recordType)
    if (typeCode <= 0 || typeCode > 65535) {
        dnsInvalidName("DNS query type is outside the 16-bit range")
    }
    /*
     * Presentation form is labels joined by dots; the wire form replaces each
     * dot with a length byte and appends the root terminator, so it is exactly
     * two bytes longer. Sizing the buffer up front keeps encoding to one
     * allocation.
     */
    let nameBytes = if (canonical == ".") { 1 } else { canonical.size + 2 }
    let output = ByteBuffer(initialCapacity: DnsHeaderBytes + nameBytes + 4)
    appendU16(output, Int64(id))
    appendU16(output, 0x0100)
    appendU16(output, 1)
    appendU16(output, 0)
    appendU16(output, 0)
    appendU16(output, 0)
    if (canonical == ".") {
        output.append(0u8)
    } else {
        var start: Int64 = 0
        while (start < canonical.size) {
            var stop = start
            while (stop < canonical.size && canonical[stop] != 0x2Eu8) { stop++ }
            output.append(UInt8(UInt64(stop - start)))
            for (index in start..stop) { output.append(canonical[index]) }
            start = stop + 1
        }
        output.append(0u8)
    }
    appendU16(output, typeCode)
    appendU16(output, DnsClassInternet)
    output.toArray()
}

/* Numeric wire type code for a record type; unknown types keep their value. */
public func dnsTypeCode(recordType: DnsRecordType): Int64 {
    match (recordType) {
        case DnsRecordType.A => 1
        case DnsRecordType.AAAA => 28
        case DnsRecordType.CNAME => 5
        case DnsRecordType.SRV => 33
        case DnsRecordType.TXT => 16
        case DnsRecordType.MX => 15
        case DnsRecordType.PTR => 12
        case DnsRecordType.SOA => 6
        case DnsRecordType.Unknown(value) => value
    }
}

/* Header fields plus the combined record count the sections must supply. */
private struct ParsedDnsHeader {
    let transactionId: UInt16
    let isResponse: Bool
    let opcode: Int64
    let truncated: Bool
    let responseCode: Int64
    let questionCount: Int64
    let answerCount: Int64
    let authorityCount: Int64
    let additionalCount: Int64
    let recordCount: Int64

    init(
        transactionId: UInt16,
        isResponse: Bool,
        opcode: Int64,
        truncated: Bool,
        responseCode: Int64,
        questionCount: Int64,
        answerCount: Int64,
        authorityCount: Int64,
        additionalCount: Int64
    ) {
        this.transactionId = transactionId
        this.isResponse = isResponse
        this.opcode = opcode
        this.truncated = truncated
        this.responseCode = responseCode
        this.questionCount = questionCount
        this.answerCount = answerCount
        this.authorityCount = authorityCount
        this.additionalCount = additionalCount
        this.recordCount = answerCount + authorityCount + additionalCount
    }
}

/*
 * Strict bounded reader over one complete DNS message. One instance owns the
 * per-message seen-offset map, the reusable expanded-name buffer and the
 * pointer chain, so a parse allocates no per-name bookkeeping.
 */
private class DnsReader {
    private let message: ByteView
    private let limits: DnsParserLimits
    private let knownOffsets: Array<Bool>
    private let nameScratch: Array<Byte>
    private let seenPointers: Array<Int64>

    init(message: ByteView, limits: DnsParserLimits) {
        /*
         * The size bound is decided before the offset map is allocated, so an
         * oversized message never costs memory proportional to its length.
         */
        if (message.size < DnsHeaderBytes || message.size > limits.maximumMessageBytes) {
            dnsMalformed("DNS message length is outside the configured bounds")
        }
        this.message = message
        this.limits = limits
        this.knownOffsets = Array<Bool>(message.size, repeat: false)
        this.nameScratch = Array<Byte>(limits.maximumNameBytes, repeat: 0u8)
        this.seenPointers = Array<Int64>(limits.maximumIndirections, repeat: 0)
    }

    func header(): ParsedDnsHeader {
        let flags = readU16(2)
        if ((flags & 0x0040u16) != 0u16) { dnsMalformed("DNS header uses the reserved Z flag") }
        let questionCount = Int64(readU16(4))
        let answerCount = Int64(readU16(6))
        let authorityCount = Int64(readU16(8))
        let additionalCount = Int64(readU16(10))
        if (questionCount > limits.maximumQuestions) {
            dnsMalformed("DNS question count exceeds the configured limit")
        }
        if (answerCount + authorityCount + additionalCount > limits.maximumRecords) {
            dnsMalformed("DNS record count exceeds the configured limit")
        }
        ParsedDnsHeader(
            readU16(0),
            (flags & 0x8000u16) != 0u16,
            Int64((flags >> 11) & 0x000Fu16),
            (flags & 0x0200u16) != 0u16,
            Int64(flags & 0x000Fu16),
            questionCount,
            answerCount,
            authorityCount,
            additionalCount
        )
    }

    func questions(start: Int64, count: Int64): (Array<DnsQuestion>, Int64) {
        var offset = start
        let parsed = ArrayList<DnsQuestion>()
        for (_ in 0..count) {
            let (name, afterName) = compressedName(offset)
            if (afterName > message.size - 4) { dnsMalformed("DNS question is truncated") }
            parsed.add(DnsQuestion(name, recordTypeOf(Int64(readU16(afterName))), readU16(afterName + 2)))
            offset = afterName + 4
        }
        (parsed.toArray(), offset)
    }

    func resourceRecord(start: Int64): (DnsRecord, Int64) {
        let (name, afterName) = compressedName(start)
        if (afterName > message.size - 10) { dnsMalformed("DNS resource-record header is truncated") }
        let recordType = recordTypeOf(Int64(readU16(afterName)))
        let recordClass = readU16(afterName + 2)
        let ttl = readU32(afterName + 4)
        let dataLength = Int64(readU16(afterName + 8))
        let dataStart = afterName + 10
        if (dataLength > message.size - dataStart) { dnsMalformed("DNS resource-record data is truncated") }
        let dataEnd = dataStart + dataLength
        var targetName: ?String = None<String>
        var soaMinimum: ?UInt32 = None<UInt32>

        match (recordType) {
            case DnsRecordType.A =>
                if (dataLength != 4) { dnsMalformed("A record RDATA must contain exactly four bytes") }
            case DnsRecordType.AAAA =>
                if (dataLength != 16) { dnsMalformed("AAAA record RDATA must contain exactly sixteen bytes") }
            case DnsRecordType.CNAME | DnsRecordType.PTR =>
                if (dataLength < 1) { dnsMalformed("DNS target-name RDATA is empty") }
                let (target, next) = compressedName(dataStart)
                if (next != dataEnd) { dnsMalformed("DNS target name does not exactly consume its RDATA") }
                targetName = Some(target)
            case DnsRecordType.MX =>
                if (dataLength < 3) { dnsMalformed("MX record RDATA is too short") }
                let (target, next) = compressedName(dataStart + 2)
                if (next != dataEnd) { dnsMalformed("MX target does not exactly consume its RDATA") }
                targetName = Some(target)
            case DnsRecordType.SRV =>
                if (dataLength < 7) { dnsMalformed("SRV record RDATA is too short") }
                let (target, next) = uncompressedName(dataStart + 6, dataEnd)
                if (next != dataEnd) { dnsMalformed("SRV target does not exactly consume its RDATA") }
                targetName = Some(target)
            case DnsRecordType.TXT =>
                validateTxt(dataStart, dataEnd)
            case DnsRecordType.SOA =>
                if (dataLength < 22) { dnsMalformed("SOA record RDATA is too short") }
                let (_, afterPrimary) = compressedName(dataStart)
                if (afterPrimary >= dataEnd) { dnsMalformed("SOA primary name escapes its RDATA") }
                let (_, afterMailbox) = compressedName(afterPrimary)
                if (afterMailbox > dataEnd || dataEnd - afterMailbox != 20) {
                    dnsMalformed("SOA RDATA must end with exactly five 32-bit fields")
                }
                soaMinimum = Some(readU32(afterMailbox + 16))
            case DnsRecordType.Unknown(code) =>
                /* RFC 1035 legacy name fields can be compression targets for later records. */
                let nameCount = match (code) {
                    case 2 | 3 | 4 | 7 | 8 | 9 => 1
                    case 14 => 2
                    case _ => 0
                }
                if (nameCount > 0) {
                    var cursor = dataStart
                    for (_ in 0..nameCount) {
                        if (cursor >= dataEnd) { dnsMalformed("DNS legacy name RDATA is truncated") }
                        let (_, next) = compressedName(cursor)
                        if (next > dataEnd) { dnsMalformed("DNS legacy name escapes its RDATA") }
                        cursor = next
                    }
                    if (cursor != dataEnd) {
                        dnsMalformed("DNS legacy names do not exactly consume their RDATA")
                    }
                }
        }

        (
            DnsRecord(
                name, recordType, recordClass, ttl, copyRange(dataStart, dataLength),
                targetName: targetName, soaMinimum: soaMinimum
            ),
            dataEnd
        )
    }

    func compressedName(start: Int64): (String, Int64) {
        if (start < DnsHeaderBytes || start >= message.size) {
            dnsMalformed("DNS name offset is outside the message")
        }
        var cursor = start
        var next = start
        var jumped = false
        var hops: Int64 = 0
        var expanded: Int64 = 0

        while (true) {
            if (cursor >= message.size) { dnsMalformed("DNS name is truncated") }
            let marker = message[cursor]
            if ((marker & 0xC0u8) == 0xC0u8) {
                if (cursor + 1 >= message.size) { dnsMalformed("DNS compression pointer is truncated") }
                let pointer = Int64((UInt16(marker & 0x3Fu8) << 8) | UInt16(message[cursor + 1]))
                if (pointer < DnsHeaderBytes || pointer >= cursor || pointer >= message.size ||
                    !knownOffsets[pointer]) {
                    dnsMalformed("DNS compression pointer does not reference an earlier validated label")
                }
                if (hops >= limits.maximumIndirections) {
                    dnsMalformed("DNS compression indirection limit exceeded")
                }
                for (seen in 0..hops) {
                    if (seenPointers[seen] == pointer) { dnsMalformed("DNS compression loop detected") }
                }
                seenPointers[hops] = pointer
                mark(cursor)
                hops++
                if (!jumped) {
                    next = cursor + 2
                    jumped = true
                }
                cursor = pointer
                continue
            }
            if ((marker & 0xC0u8) != 0u8) { dnsMalformed("DNS label uses a reserved length encoding") }
            let length = Int64(marker)
            if (length == 0) {
                mark(cursor)
                if (!jumped) { next = cursor + 1 }
                break
            }
            if (cursor + 1 > message.size - length) { dnsMalformed("DNS label exceeds the message bounds") }
            expanded = appendLabel(cursor + 1, length, expanded)
            mark(cursor)
            cursor += 1 + length
        }
        (nameText(expanded), next)
    }

    func uncompressedName(start: Int64, end: Int64): (String, Int64) {
        if (start < DnsHeaderBytes || start >= end || end > message.size) {
            dnsMalformed("uncompressed DNS name bounds are invalid")
        }
        var cursor = start
        var expanded: Int64 = 0
        while (cursor < end) {
            let marker = message[cursor]
            if ((marker & 0xC0u8) != 0u8) { dnsMalformed("SRV target must not use DNS name compression") }
            let length = Int64(marker)
            if (length == 0) {
                mark(cursor)
                return (nameText(expanded), cursor + 1)
            }
            if (cursor + 1 > end - length) { dnsMalformed("uncompressed DNS label escapes its RDATA") }
            expanded = appendLabel(cursor + 1, length, expanded)
            mark(cursor)
            cursor += 1 + length
        }
        dnsMalformed("uncompressed DNS name is truncated")
    }

    /*
     * Copies and lowercases one label into the expanded-name buffer, adding the
     * presentation dot when this is not the first label. Returns the new
     * expanded length; both the length and the byte checks are done here so
     * the buffer is never written past `maximumNameBytes`.
     */
    private func appendLabel(source: Int64, length: Int64, expanded: Int64): Int64 {
        if (length <= 0 || length > 63) { dnsMalformed("DNS label length is invalid") }
        let start = if (expanded == 0) { expanded } else { expanded + 1 }
        if (start + length > limits.maximumNameBytes) {
            dnsMalformed("DNS name exceeds the expanded-name limit")
        }
        if (expanded > 0) { nameScratch[expanded] = 0x2Eu8 }
        for (index in 0..length) {
            let value = message[source + index]
            if (!dnsAsciiLabelByte(value)) { dnsMalformed("DNS name contains an unsupported label byte") }
            nameScratch[start + index] = dnsAsciiLower(value)
        }
        if (!dnsAsciiLabelEdge(nameScratch[start]) || !dnsAsciiLabelEdge(nameScratch[start + length - 1])) {
            dnsMalformed("DNS label may not start or end with a hyphen")
        }
        start + length
    }

    /* One allocation per RDATA; the view keeps the copy a single pass. */
    private func copyRange(start: Int64, length: Int64): Array<Byte> {
        let owned = Array<Byte>(length, repeat: 0u8)
        message.slice(start, length).copyTo(owned)
        owned
    }

    private func nameText(length: Int64): String {
        if (length == 0) { return "." }
        String.fromUtf8(nameScratch.slice(0, length))
    }

    private func mark(offset: Int64): Unit { knownOffsets[offset] = true }

    private func readU16(offset: Int64): UInt16 {
        (UInt16(message[offset]) << 8) | UInt16(message[offset + 1])
    }

    private func readU32(offset: Int64): UInt32 {
        (UInt32(message[offset]) << 24) |
            (UInt32(message[offset + 1]) << 16) |
            (UInt32(message[offset + 2]) << 8) |
            UInt32(message[offset + 3])
    }

    private func validateTxt(start: Int64, end: Int64): Unit {
        if (start == end) { dnsMalformed("TXT RDATA must contain at least one length-prefixed segment") }
        var cursor = start
        while (cursor < end) {
            let length = Int64(message[cursor])
            cursor++
            if (length > end - cursor) { dnsMalformed("TXT segment exceeds its RDATA") }
            cursor += length
        }
    }
}

private func recordTypeOf(code: Int64): DnsRecordType {
    match (code) {
        case 1 => DnsRecordType.A
        case 28 => DnsRecordType.AAAA
        case 5 => DnsRecordType.CNAME
        case 33 => DnsRecordType.SRV
        case 16 => DnsRecordType.TXT
        case 15 => DnsRecordType.MX
        case 12 => DnsRecordType.PTR
        case 6 => DnsRecordType.SOA
        case _ => DnsRecordType.Unknown(code)
    }
}

private func appendU16(output: ByteBuffer, value: Int64): Unit {
    output.append(UInt8(UInt64((value >> 8) & 0xFF)))
    output.append(UInt8(UInt64(value & 0xFF)))
}

private func dnsAsciiLabelByte(value: Byte): Bool {
    dnsAsciiAlphaNumeric(value) || value == 0x2Du8 || value == 0x5Fu8
}

private func dnsAsciiLabelEdge(value: Byte): Bool {
    dnsAsciiAlphaNumeric(value) || value == 0x5Fu8
}

private func dnsAsciiAlphaNumeric(value: Byte): Bool {
    (value >= 0x61u8 && value <= 0x7Au8) ||
        (value >= 0x41u8 && value <= 0x5Au8) ||
        (value >= 0x30u8 && value <= 0x39u8)
}

private func dnsAsciiLower(value: Byte): Byte {
    if (value >= 0x41u8 && value <= 0x5Au8) { value + 32u8 } else { value }
}

private func validateSummaryCounts(
    answerCount: Int64,
    questionCount: Int64,
    authorityCount: Int64,
    additionalCount: Int64,
    opcode: Int64,
    responseCode: Int64,
    actualQuestions: Int64,
    actualRecords: Int64,
    headerOnly: Bool
): Unit {
    if (answerCount < 0 || answerCount > 65535 ||
        questionCount < 0 || questionCount > 65535 ||
        authorityCount < 0 || authorityCount > 65535 ||
        additionalCount < 0 || additionalCount > 65535) {
        throw IllegalArgumentException("DNS section counts must fit unsigned 16-bit fields")
    }
    if (answerCount + authorityCount + additionalCount > 65535) {
        throw IllegalArgumentException("DNS combined record count exceeds the bounded range")
    }
    if (opcode < 0 || opcode > 15 || responseCode < 0 || responseCode > 15) {
        throw IllegalArgumentException("DNS opcode and response code must fit four bits")
    }
    if (actualQuestions != questionCount) {
        throw IllegalArgumentException("DNS question count does not match the owned questions")
    }
    if (headerOnly) {
        if (actualRecords != 0) {
            throw IllegalArgumentException("DNS header-only summary must not own records")
        }
    } else if (actualRecords != answerCount + authorityCount + additionalCount) {
        throw IllegalArgumentException("DNS record counts do not match the ordered records")
    }
}

/* Bad bytes: the message, not the caller's input, is at fault. */
private func dnsMalformed(message: String): Nothing {
    throw DnsWireError(DnsWireProblem.Malformed, message)
}

/* Bad caller input: a name or type that cannot be put on the wire. */
private func dnsInvalidName(message: String): Nothing {
    throw DnsWireError(DnsWireProblem.InvalidName, message)
}
