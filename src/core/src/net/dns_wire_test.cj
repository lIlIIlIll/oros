package oros.net

/*
 * Regression tests for the bounded DNS wire codec, adapted from Wirestack
 * `src/net/dns_wire_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.net`; fixtures are real byte arrays
 * parsed through both public entry points (`Array<Byte>` and `ByteView`);
 * rejection is asserted on the local `DnsWireError` problem instead of a
 * resolver error type; the upstream evidence-line printout is dropped. The packet fixtures and the malformed,
 * duplicate, forward, cycle, underflow, prefix and ownership checks are the
 * upstream ones, plus round-trip coverage for the public encoder and the
 * truncated response envelope.
 */

@When[test]
import oros.bytes.ByteView
@When[test]
import std.collection.ArrayList
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func expectCount(what: String, actual: Int64, expected: Int64): Unit {
    if (actual != expected) { throw IllegalStateException("${what}: ${actual} != ${expected}") }
}

@When[test]
private func expectText(what: String, actual: String, expected: String): Unit {
    if (actual != expected) { throw IllegalStateException(what + ": " + actual + " != " + expected) }
}

@When[test]
private func expectWire(what: String, actual: Array<Byte>, expected: Array<Byte>): Unit {
    if (actual.size != expected.size) {
        throw IllegalStateException("${what}: size ${actual.size} != ${expected.size}")
    }
    for (index in 0..expected.size) {
        if (actual[index] != expected[index]) {
            throw IllegalStateException("${what}: byte ${index} is ${Int64(actual[index])}, expected ${Int64(expected[index])}")
        }
    }
}

/* The message bytes themselves are at fault. */
@When[test]
private func expectMalformed(what: String, action: () -> Unit): Unit {
    try {
        action()
    } catch (error: DnsWireError) {
        match (error.problem) {
            case DnsWireProblem.Malformed => return
            case _ => throw IllegalStateException("${what}: rejected as InvalidName, not Malformed")
        }
    }
    throw IllegalStateException("${what}: malformed bytes were accepted")
}

/* The caller's name or type is at fault. */
@When[test]
private func expectInvalidName(what: String, action: () -> Unit): Unit {
    try {
        action()
    } catch (error: DnsWireError) {
        match (error.problem) {
            case DnsWireProblem.InvalidName => return
            case _ => throw IllegalStateException("${what}: malformed as Malformed, not InvalidName")
        }
    }
    throw IllegalStateException("${what}: an invalid name was encoded")
}

@When[test]
private func expectIllegalArgument(what: String, action: () -> Unit): Unit {
    try {
        action()
    } catch (_: IllegalArgumentException) {
        return
    }
    throw IllegalStateException("${what}: expected IllegalArgumentException")
}

/* Parses the fixture through the standard-array entry point. */
@When[test]
private func parsed(wire: ArrayList<Byte>, limits!: DnsParserLimits = DnsParserLimits()): DnsMessageSummary {
    dnsParse(wire.toArray(), limits: limits)
}

/* Compressed CNAME/PTR/MX/SRV targets, binary TXT, SOA and unknown RDATA. */
@When[test]
@Test
func decodesCompressedTargetsBinaryTxtSoaAndUnknownData(): Unit {
    let message = dnsTestHeader(0x1234, 0x8180, 1, 7, 0, 0)
    dnsTestAppendQuestion(message, "Example.COM", 1)
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 5, [0xC0u8, 0x0Cu8])
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 12, [0xC0u8, 0x0Cu8])
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 15, [0u8, 10u8, 0xC0u8, 0x0Cu8])
    let srv = ArrayList<Byte>()
    for (value in [0u8, 1u8, 0u8, 2u8, 1u8, 187u8]) { srv.add(value) }
    dnsTestAppendName(srv, "Target.Example")
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 33, srv.toArray())
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 16, [3u8, 0u8, 255u8, 65u8, 0u8])
    let soa = ArrayList<Byte>()
    soa.add(0xC0u8)
    soa.add(0x0Cu8)
    soa.add(0xC0u8)
    soa.add(0x0Cu8)
    for (value in [1u32, 2u32, 3u32, 4u32, 30u32]) { dnsTestAppendU32(soa, value) }
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 6, soa.toArray())
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 65280, [0xDEu8, 0xADu8])

    let summary = parsed(message)
    expectCount("transaction id", Int64(summary.transactionId), 0x1234)
    if (!summary.isResponse) { throw IllegalStateException("QR bit was not decoded") }
    expectCount("opcode", summary.opcode, 0)
    expectText("question name", summary.questions[0].name, "example.com")
    expectCount("record count", summary.records.size, 7)
    expectText("CNAME target", dnsTestTarget(summary.records[0]), "example.com")
    expectText("PTR target", dnsTestTarget(summary.records[1]), "example.com")
    expectText("MX target", dnsTestTarget(summary.records[2]), "example.com")
    expectText("SRV target", dnsTestTarget(summary.records[3]), "target.example")
    expectWire("TXT RDATA", summary.records[4].data(), [3u8, 0u8, 255u8, 65u8, 0u8])
    match (summary.records[5].soaMinimum) {
        case Some(value) => expectCount("SOA minimum", Int64(value), 30)
        case None => throw IllegalStateException("SOA minimum was not decoded")
    }
    match (summary.records[6].recordType) {
        case DnsRecordType.Unknown(value) => expectCount("unknown type", value, 65280)
        case _ => throw IllegalStateException("unknown record type was not preserved")
    }
    expectWire("unknown RDATA", summary.records[6].data(), [0xDEu8, 0xADu8])
}

/* Answer, authority and additional boundaries stay visible in one ordering. */
@When[test]
@Test
func recordOrderMakesAnswerAuthorityAndAdditionalBoundariesExplicit(): Unit {
    let message = dnsTestHeader(7, 0x8180, 1, 1, 1, 1)
    dnsTestAppendQuestion(message, "ordered.example", 1)
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 1, [1u8, 1u8, 1u8, 1u8])
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 1, [2u8, 2u8, 2u8, 2u8])
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 1, [3u8, 3u8, 3u8, 3u8])

    let summary = parsed(message)
    expectCount("answer count", summary.answerCount, 1)
    expectCount("authority count", summary.authorityCount, 1)
    expectCount("additional count", summary.additionalCount, 1)
    expectWire("first answer", summary.records[0].data(), [1u8, 1u8, 1u8, 1u8])
    expectWire("authority", summary.records[summary.answerCount].data(), [2u8, 2u8, 2u8, 2u8])
    expectWire(
        "additional",
        summary.records[summary.answerCount + summary.authorityCount].data(),
        [3u8, 3u8, 3u8, 3u8]
    )
}

/* Parsed values and public constructors own their sections. */
@When[test]
@Test
func summariesAndRecordsOwnParserAndConstructorInputs(): Unit {
    let message = dnsTestHeader(9, 0x8180, 1, 1, 0, 0)
    dnsTestAppendQuestion(message, "owned.example", 1)
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 1, [10u8, 20u8, 30u8, 40u8])
    let wire = message.toArray()
    let summary = dnsParse(wire)

    wire[wire.size - 1] = 99u8
    let returnedData = summary.records[0].data()
    returnedData[0] = 99u8
    let supplied = [summary.records[0]]
    let constructed = DnsMessageSummary(9u16, 1, false, records: supplied)
    supplied[0] = DnsRecord("changed.example", DnsRecordType.A, 1u16, 0u32, [9u8, 9u8, 9u8, 9u8])

    expectText("parsed owner", summary.records[0].name, "owned.example")
    expectWire("parsed RDATA", summary.records[0].data(), [10u8, 20u8, 30u8, 40u8])
    expectText("constructed owner", constructed.records[0].name, "owned.example")
}

/* Public summary construction rejects counts the wire cannot carry. */
@When[test]
@Test
func publicSummaryRejectsCountsBeyondWireAndCombinedRecordBounds(): Unit {
    let wire = dnsTestHeader(1, 0x8180, 1, 1, 0, 0)
    dnsTestAppendQuestion(wire, "limit.test", 1)
    dnsTestAppendRecord(wire, [0xC0u8, 0x0Cu8], 1, [127u8, 0u8, 0u8, 1u8])
    let parsedSummary = parsed(wire)
    let questions = Array<DnsQuestion>(65536, repeat: parsedSummary.questions[0])
    let records = Array<DnsRecord>(65536, repeat: parsedSummary.records[0])
    expectIllegalArgument("question count beyond 16 bits") { =>
        DnsMessageSummary(1u16, 0, false, questionCount: 65536, questions: questions)
        ()
    }
    expectIllegalArgument("record count beyond 16 bits") { =>
        DnsMessageSummary(1u16, 65536, false, records: records)
        ()
    }
    expectIllegalArgument("combined count beyond the bounded range") { =>
        DnsMessageSummary(1u16, 32768, false, authorityCount: 32768, records: records)
        ()
    }
    let bounded = DnsMessageSummary(
        1u16, 32768, false, authorityCount: 32767,
        records: Array<DnsRecord>(65535, repeat: parsedSummary.records[0])
    )
    expectWire("last owned record", bounded.records[65534].data(), [127u8, 0u8, 0u8, 1u8])
}

/* Question identity survives; declared-but-missing record bytes do not. */
@When[test]
@Test
func parserPreservesQuestionIdentityAndRejectsIncompleteRecords(): Unit {
    let wire = dnsTestHeader(0xBEEF, 0x0100, 1, 0, 0, 0)
    dnsTestAppendQuestion(wire, "_HTTPS._TCP.Example.COM", 33)
    let query = wire.toArray()
    let parsedQuery = dnsParse(ByteView(query))
    if (parsedQuery.isResponse) { throw IllegalStateException("a query was reported as a response") }
    expectCount("query opcode", parsedQuery.opcode, 0)
    expectCount("query question count", parsedQuery.questionCount, 1)
    expectText("canonical question name", parsedQuery.questions[0].name, "_https._tcp.example.com")
    match (parsedQuery.questions[0].recordType) {
        case DnsRecordType.SRV => ()
        case _ => throw IllegalStateException("SRV question type was not preserved")
    }
    expectCount("question class", Int64(parsedQuery.questions[0].recordClass), 1)

    let opcodeMessage = dnsTestHeader(1, 0x9000, 0, 0, 0, 0)
    let opcodeSummary = parsed(opcodeMessage)
    if (!opcodeSummary.isResponse) { throw IllegalStateException("QR bit was not decoded") }
    expectCount("opcode", opcodeSummary.opcode, 2)

    let truncated = query.clone()
    truncated[2] = 0x83u8
    truncated[3] = 0x00u8
    truncated[6] = 0u8
    truncated[7] = 1u8
    expectMalformed("record count without record bytes") { => dnsParse(ByteView(truncated)); () }
}

/* The canonical ASCII profile rejects every ambiguous label spelling. */
@When[test]
@Test
func asciiNameProfileRejectsAmbiguousLabels(): Unit {
    /*
     * Host-and-port spellings, user-info and URI-shaped inputs are refused
     * before DNS, exactly as the upstream host-name profile refuses them: the
     * colon, at sign, brackets, question mark and hash are all outside the
     * label byte set, so no part of a URI survives canonicalization.
     */
    for (invalid in ["a..b", "-bad.example", "bad-.example", "bad label", "a/b", "é.example",
        "example.com:443", "user@example.com", "[2001:db8::1]", "example.com/path",
        "example.com?query", "example.com#fragment"]) {
        let wire = dnsTestHeader(1, 0x8180, 1, 0, 0, 0)
        dnsTestAppendQuestion(wire, invalid, 1)
        expectMalformed("label spelling " + invalid) { => parsed(wire); () }
    }

    let message = dnsTestHeader(3, 0x8180, 1, 0, 0, 0)
    message.add(3u8)
    message.add(0x61u8)
    message.add(0x2Eu8)
    message.add(0x62u8)
    message.add(0u8)
    dnsTestAppendU16(message, 1)
    dnsTestAppendU16(message, 1)
    expectMalformed("dot inside a label") { => parsed(message); () }
}

/* Self, forward and out-of-range pointers never expand. */
@When[test]
@Test
func compressionLoopsForwardPointersAndOutOfRangePointersAreRejected(): Unit {
    for (name in [
        [0xC0u8, 0x0Cu8],
        [0xC0u8, 0x0Eu8],
        [0xFFu8, 0xFFu8]
    ]) {
        let message = dnsTestHeader(1, 0x8180, 1, 0, 0, 0)
        for (value in name) { message.add(value) }
        expectMalformed("pointer fixture") { => parsed(message); () }
    }
}

/* Configured name and section limits are enforced before allocation grows. */
@When[test]
@Test
func expandedNameAndSectionCountsRespectConfiguredBounds(): Unit {
    let question = dnsTestHeader(1, 0x8180, 1, 0, 0, 0)
    dnsTestAppendQuestion(question, "abcd", 1)
    expectMalformed("expanded name over the limit") { =>
        parsed(question, limits: DnsParserLimits(maximumNameBytes: 3))
        ()
    }

    let tooManyQuestions = dnsTestHeader(1, 0x8180, 2, 0, 0, 0)
    expectMalformed("question count over the limit") { =>
        parsed(tooManyQuestions, limits: DnsParserLimits(maximumQuestions: 1))
        ()
    }
    let tooManyRecords = dnsTestHeader(1, 0x8180, 0, 2, 0, 0)
    expectMalformed("record count over the limit") { =>
        parsed(tooManyRecords, limits: DnsParserLimits(maximumRecords: 1))
        ()
    }

    let chained = dnsTestHeader(1, 0x8180, 1, 2, 0, 0)
    dnsTestAppendQuestion(chained, "chain.example", 1)
    let firstOwner = chained.size
    dnsTestAppendRecord(chained, [0xC0u8, 0x0Cu8], 65000, Array<Byte>())
    dnsTestAppendRecord(chained, dnsTestPointer(firstOwner), 65000, Array<Byte>())
    expectMalformed("indirection over the limit") { =>
        parsed(chained, limits: DnsParserLimits(maximumIndirections: 1))
        ()
    }
}

/* Trailing bytes, the reserved flag and short sections are all refused. */
@When[test]
@Test
func completeParserRejectsTrailingAndTruncatedSectionBytes(): Unit {
    let trailing = dnsTestHeader(1, 0x8180, 0, 0, 0, 0)
    trailing.add(0u8)
    expectMalformed("trailing byte") { => parsed(trailing); () }

    let reservedHeader = dnsTestHeader(1, 0x8040, 0, 0, 0, 0)
    expectMalformed("reserved Z flag") { => parsed(reservedHeader); () }

    let shortQuestion = dnsTestHeader(1, 0x8180, 1, 0, 0, 0)
    shortQuestion.add(0u8)
    shortQuestion.add(0u8)
    expectMalformed("short question") { => parsed(shortQuestion); () }

    let shortRecord = dnsTestHeader(1, 0x8180, 0, 1, 0, 0)
    shortRecord.add(0u8)
    dnsTestAppendU16(shortRecord, 1)
    dnsTestAppendU16(shortRecord, 1)
    dnsTestAppendU32(shortRecord, 1u32)
    dnsTestAppendU16(shortRecord, 4)
    shortRecord.add(1u8)
    shortRecord.add(2u8)
    expectMalformed("short record RDATA") { => parsed(shortRecord); () }
}

/* Typed RDATA lengths and TXT segment lengths are exact. */
@When[test]
@Test
func typedRdataLengthsAndTxtSegmentsAreExact(): Unit {
    for ((typeCode, data) in [
        (Int64(1), [1u8, 2u8, 3u8]),
        (Int64(28), Array<Byte>(15, repeat: 0u8)),
        (Int64(16), [4u8, 1u8, 2u8]),
        (Int64(16), Array<Byte>())
    ]) {
        let message = dnsTestHeader(1, 0x8180, 0, 1, 0, 0)
        dnsTestAppendRecord(message, [0u8], typeCode, data)
        expectMalformed("RDATA length for type ${typeCode}") { => parsed(message); () }
    }
}

/* A compressed RDATA name cannot borrow bytes from a neighbouring record. */
@When[test]
@Test
func compressedRdataNamesCannotConsumeNeighboringRecordBytes(): Unit {
    let extra = dnsTestHeader(1, 0x8180, 1, 1, 0, 0)
    dnsTestAppendQuestion(extra, "escape.example", 1)
    dnsTestAppendRecord(extra, [0xC0u8, 0x0Cu8], 5, [0xC0u8, 0x0Cu8, 0u8])
    expectMalformed("target name past its RDATA") { => parsed(extra); () }

    let escape = dnsTestHeader(1, 0x8180, 1, 2, 0, 0)
    dnsTestAppendQuestion(escape, "escape.example", 1)
    dnsTestAppendRecord(escape, [0xC0u8, 0x0Cu8], 5, [1u8, 0x61u8])
    dnsTestAppendRecord(escape, [0u8], 1, [1u8, 2u8, 3u8, 4u8])
    expectMalformed("label escaping its RDATA") { => parsed(escape); () }
}

/* SRV targets are never compressed, even when the pointer is in bounds. */
@When[test]
@Test
func srvTargetCompressionIsRejectedEvenWhenPointerIsInBounds(): Unit {
    let message = dnsTestHeader(1, 0x8180, 1, 1, 0, 0)
    dnsTestAppendQuestion(message, "_svc._tcp.example", 33)
    dnsTestAppendRecord(
        message, [0xC0u8, 0x0Cu8], 33,
        [0u8, 1u8, 0u8, 2u8, 0u8, 80u8, 0xC0u8, 0x0Cu8]
    )
    expectMalformed("compressed SRV target") { => parsed(message); () }
}

/* Section metadata that would blur the section boundaries is refused. */
@When[test]
@Test
func summaryConstructorRejectsSectionMetadataThatCouldBlurBoundaries(): Unit {
    expectIllegalArgument("answer count without records") { =>
        DnsMessageSummary(1u16, 1, false, questionCount: 0, records: Array<DnsRecord>())
        ()
    }
}

/* An additional owner may point at the authority nameserver name. */
@When[test]
@Test
func additionalOwnerMayReferenceAuthorityNameserverTarget(): Unit {
    let message = dnsTestHeader(0x1234, 0x8180, 1, 1, 1, 1)
    dnsTestAppendQuestion(message, "example.test", 1)
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 1, [192u8, 0u8, 2u8, 1u8])
    let nameserverOffset = message.size + 12
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 2, [2u8, 0x6Eu8, 0x73u8, 0xC0u8, 0x0Cu8])
    dnsTestAppendRecord(message, dnsTestPointer(nameserverOffset), 1, [192u8, 0u8, 2u8, 53u8])
    let summary = parsed(message)
    expectWire("answer RDATA", summary.records[0].data(), [192u8, 0u8, 2u8, 1u8])
    expectText("additional owner", summary.records[2].name, "ns.example.test")
    expectWire("additional RDATA", summary.records[2].data(), [192u8, 0u8, 2u8, 53u8])
}

/* The second legacy mailbox name of a type-14 record is also a target. */
@When[test]
@Test
func additionalOwnerMayReferenceSecondLegacyMailboxName(): Unit {
    let message = dnsTestHeader(1, 0x8180, 1, 0, 1, 1)
    dnsTestAppendQuestion(message, "example.test", 1)
    let mailboxOffset = message.size + 14
    let data: Array<Byte> = [0xC0u8, 0x0Cu8, 3u8, 0x65u8, 0x72u8, 0x72u8, 0xC0u8, 0x0Cu8]
    dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], 14, data)
    dnsTestAppendRecord(message, dnsTestPointer(mailboxOffset), 1, [192u8, 0u8, 2u8, 9u8])
    let summary = parsed(message)
    expectWire("mailbox RDATA", summary.records[0].data(), data)
    expectText("additional owner", summary.records[1].name, "err.example.test")
    expectWire("additional RDATA", summary.records[1].data(), [192u8, 0u8, 2u8, 9u8])

    let missingMailbox = dnsTestHeader(1, 0x8180, 1, 1, 0, 0)
    dnsTestAppendQuestion(missingMailbox, "example.test", 14)
    dnsTestAppendRecord(missingMailbox, [0xC0u8, 0x0Cu8], 14, [0xC0u8, 0x0Cu8])
    expectMalformed("truncated legacy mailbox") { => parsed(missingMailbox); () }
}

/* The encoder emits canonical questions that the parser reads back exactly. */
@When[test]
@Test
func encodedQueriesRoundTripThroughTheParser(): Unit {
    expectText("root canonical form", dnsCanonicalName("."), ".")
    expectText("trailing dot removed", dnsCanonicalName("_HTTPS._TCP.Example.COM."),
        "_https._tcp.example.com")

    let query = dnsEncodeQuery("_HTTPS._TCP.Example.COM.", DnsRecordType.SRV, 0xBEEF)
    expectWire(
        "encoded SRV query",
        query,
        [
            0xBEu8, 0xEFu8, 0x01u8, 0x00u8,
            0x00u8, 0x01u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8,
            0x06u8, 0x5Fu8, 0x68u8, 0x74u8, 0x74u8, 0x70u8, 0x73u8,
            0x04u8, 0x5Fu8, 0x74u8, 0x63u8, 0x70u8,
            0x07u8, 0x65u8, 0x78u8, 0x61u8, 0x6Du8, 0x70u8, 0x6Cu8, 0x65u8,
            0x03u8, 0x63u8, 0x6Fu8, 0x6Du8, 0x00u8,
            0x00u8, 0x21u8, 0x00u8, 0x01u8
        ]
    )
    let summary = dnsParse(query)
    if (summary.isResponse) { throw IllegalStateException("an encoded query was read as a response") }
    expectCount("round-trip transaction id", Int64(summary.transactionId), 0xBEEF)
    expectCount("round-trip question count", summary.questionCount, 1)
    expectText("round-trip name", summary.questions[0].name, "_https._tcp.example.com")
    match (summary.questions[0].recordType) {
        case DnsRecordType.SRV => ()
        case _ => throw IllegalStateException("round-trip question type changed")
    }
    expectCount("round-trip question class", Int64(summary.questions[0].recordClass), 1)

    let root = dnsParse(dnsEncodeQuery(".", DnsRecordType.AAAA, 1))
    expectText("root question name", root.questions[0].name, ".")
    match (root.questions[0].recordType) {
        case DnsRecordType.AAAA => ()
        case _ => throw IllegalStateException("root question type changed")
    }

    let unknown = dnsParse(dnsEncodeQuery("example.test", DnsRecordType.Unknown(65280), 2))
    match (unknown.questions[0].recordType) {
        case DnsRecordType.Unknown(value) => expectCount("unknown query type", value, 65280)
        case _ => throw IllegalStateException("unknown query type was not preserved")
    }

    expectInvalidName("empty name") { => dnsEncodeQuery("", DnsRecordType.A, 1); () }
    expectInvalidName("empty label") { => dnsEncodeQuery("a..b", DnsRecordType.A, 1); () }
    expectInvalidName("leading hyphen") { => dnsEncodeQuery("-bad.example", DnsRecordType.A, 1); () }
    expectInvalidName("trailing hyphen") { => dnsEncodeQuery("bad-.example", DnsRecordType.A, 1); () }
    expectInvalidName("space in label") { => dnsEncodeQuery("bad label", DnsRecordType.A, 1); () }
    expectInvalidName("slash in label") { => dnsEncodeQuery("a/b", DnsRecordType.A, 1); () }
    expectInvalidName("non-ASCII label") { => dnsEncodeQuery("é.example", DnsRecordType.A, 1); () }
    expectInvalidName("label over 63 bytes") { =>
        dnsEncodeQuery(dnsTestLongLabel(64), DnsRecordType.A, 1)
        ()
    }
    expectInvalidName("type code over 16 bits") { =>
        dnsEncodeQuery("example.test", DnsRecordType.Unknown(65536), 1)
        ()
    }
    expectInvalidName("zero type code") { =>
        dnsEncodeQuery("example.test", DnsRecordType.Unknown(0), 1)
        ()
    }
    /*
     * The same URI-shaped spellings the profile test rejects as wire input are
     * also refused by the encoder, so no caller can smuggle one into a query.
     */
    for (invalid in ["example.com:443", "user@example.com", "[2001:db8::1]",
        "example.com?query", "example.com#fragment"]) {
        expectInvalidName("URI-shaped name " + invalid) { => dnsEncodeQuery(invalid, DnsRecordType.A, 1); () }
    }
}

/*
 * The profile's two length edges are exactly the DNS ones: a label of 63 bytes
 * and a presentation name of 253 bytes are accepted, and one byte more in
 * either place is refused. The accepted side goes through the real encoder and
 * parser, so a widened or narrowed limit fails here rather than in a consumer.
 */
@When[test]
@Test
func exactLabelAndHostLengthBoundariesAreAcceptedAndOneByteMoreIsNot(): Unit {
    expectText("ASCII A-label", dnsCanonicalName("XN--BCHER-KVA.Example."), "xn--bcher-kva.example")
    let label63 = dnsTestLongLabel(63)
    let maximum = "${label63}.${label63}.${label63}.${dnsTestLongLabel(61)}"
    expectCount("maximum presentation name", maximum.size, 253)
    expectText("63-byte labels are kept", dnsCanonicalName(maximum), maximum)
    let encoded = dnsParse(dnsEncodeQuery("${maximum}.", DnsRecordType.A, 7))
    expectText("253-byte question survives the wire", encoded.questions[0].name, maximum)

    expectInvalidName("254-byte host name") { =>
        dnsEncodeQuery("${label63}.${label63}.${label63}.${dnsTestLongLabel(62)}", DnsRecordType.A, 1)
        ()
    }
    expectInvalidName("64-byte label") { =>
        let _ = dnsCanonicalName("${dnsTestLongLabel(64)}.example")
        ()
    }
}

/* A truncated response is identifiable from its header and questions alone. */
@When[test]
@Test
func envelopeParserAcceptsTruncatedResponsesAndRequiresQr(): Unit {
    let truncated = dnsTestHeader(0x4242, 0x8380, 1, 3, 0, 0)
    dnsTestAppendQuestion(truncated, "Envelope.Example", 1)
    let summary = dnsParseResponseEnvelope(truncated.toArray())
    if (!summary.isResponse || !summary.truncated) {
        throw IllegalStateException("envelope flags were not decoded")
    }
    expectCount("declared answer count", summary.answerCount, 3)
    expectCount("owned record count", summary.records.size, 0)
    expectText("envelope question name", summary.questions[0].name, "envelope.example")

    let answer = dnsTestHeader(0x4242, 0x8180, 1, 1, 0, 0)
    dnsTestAppendQuestion(answer, "answer.example", 1)
    dnsTestAppendRecord(answer, [0xC0u8, 0x0Cu8], 1, [192u8, 0u8, 2u8, 7u8])
    expectCount("owned record count", dnsParseResponseEnvelope(answer.toArray()).records.size, 0)
    expectCount("strict record count", parsed(answer).records.size, 1)

    let query = dnsTestHeader(0x4242, 0x0100, 1, 0, 0, 0)
    dnsTestAppendQuestion(query, "query.example", 1)
    expectMalformed("envelope without QR") { =>
        dnsParseResponseEnvelope(query.toArray())
        ()
    }
    expectMalformed("envelope question over the limit") { =>
        dnsParseResponseEnvelope(
            dnsTestHeader(1, 0x8180, 2, 0, 0, 0).toArray(),
            limits: DnsParserLimits(maximumQuestions: 1)
        )
        ()
    }
}

/*
 * Deterministic mutation coverage over real packet fixtures. Every accepted
 * message must own its RDATA; every truncated prefix must be rejected.
 */
@When[test]
@Test
func wireMutationsRejectMalformedMessagesOrRetainOwnedSections(): Unit {
    let soa = ArrayList<Byte>()
    for (value in [0xC0u8, 0x0Cu8, 0xC0u8, 0x0Cu8]) { soa.add(value) }
    for (value in [1u32, 2u32, 3u32, 4u32, 30u32]) { dnsTestAppendU32(soa, value) }
    let seeds = ArrayList<Array<Byte>>()
    for ((kind, data) in [
        (Int64(1), [192u8, 0u8, 2u8, 1u8]),
        (Int64(28), Array<Byte>(16, repeat: 1u8)),
        (Int64(5), [0xC0u8, 0x0Cu8]),
        (Int64(12), [0xC0u8, 0x0Cu8]),
        (Int64(15), [0u8, 10u8, 0xC0u8, 0x0Cu8]),
        (Int64(33), [0u8, 1u8, 0u8, 2u8, 0u8, 80u8, 1u8, 0x61u8, 0u8]),
        (Int64(16), [3u8, 0u8, 255u8, 65u8, 0u8]),
        (Int64(6), soa.toArray()),
        (Int64(65280), [0xC0u8, 0xFFu8, 0u8, 255u8]),
        (Int64(2), [2u8, 0x6Eu8, 0x73u8, 0xC0u8, 0x0Cu8]),
        (Int64(14), [0xC0u8, 0x0Cu8, 3u8, 0x65u8, 0x72u8, 0x72u8, 0xC0u8, 0x0Cu8])
    ]) {
        let message = dnsTestHeader(8004, 0x8180, 1, 1, 0, 0)
        dnsTestAppendQuestion(message, "fuzz.example", kind)
        dnsTestAppendRecord(message, [0xC0u8, 0x0Cu8], kind, data)
        seeds.add(message.toArray())
    }
    let sections = dnsTestHeader(8004, 0x8180, 1, 1, 1, 1)
    dnsTestAppendQuestion(sections, "fuzz.example", 1)
    dnsTestAppendRecord(sections, [0xC0u8, 0x0Cu8], 1, [192u8, 0u8, 2u8, 1u8])
    let targetOffset = sections.size + 12
    dnsTestAppendRecord(sections, [0xC0u8, 0x0Cu8], 2, [2u8, 0x6Eu8, 0x73u8, 0xC0u8, 0x0Cu8])
    dnsTestAppendRecord(sections, dnsTestPointer(targetOffset), 28, Array<Byte>(16, repeat: 1u8))
    seeds.add(sections.toArray())

    let replacements = [0u8, 1u8, 12u8, 63u8, 64u8, 127u8, 128u8, 191u8, 192u8, 255u8]
    var executions: Int64 = 0
    var accepted: Int64 = 0
    var random: UInt64 = 8004
    for (seed in seeds) {
        executions++
        if (!dnsFuzzAcceptsOwnedMessage(seed.clone(), executions)) {
            throw IllegalStateException("a valid fixture seed was rejected")
        }
        accepted++
        for (index in 0..seed.size) {
            for (replacement in replacements) {
                let mutated = seed.clone()
                mutated[index] = replacement
                executions++
                if (dnsFuzzAcceptsOwnedMessage(mutated, executions)) { accepted++ }
            }
            /* Any strict prefix loses bytes the header still declares. */
            executions++
            if (dnsFuzzAcceptsOwnedMessage(seed.slice(0, index), executions)) {
                throw IllegalStateException("truncated prefix ${index} was accepted")
            }
        }
        let trailing = ArrayList<Byte>()
        for (value in seed) { trailing.add(value) }
        trailing.add(0u8)
        executions++
        if (dnsFuzzAcceptsOwnedMessage(trailing.toArray(), executions)) {
            throw IllegalStateException("a trailing byte was accepted")
        }
        for (_ in 0..128) {
            let mutated = seed.clone()
            for (_ in 0..4) {
                random = (random * 1664525u64 + 1013904223u64) & 0xFFFFFFFFu64
                let index = Int64(random % UInt64(mutated.size))
                random = (random * 1664525u64 + 1013904223u64) & 0xFFFFFFFFu64
                mutated[index] = UInt8(random & 0xFFu64)
            }
            executions++
            if (dnsFuzzAcceptsOwnedMessage(mutated, executions)) { accepted++ }
        }
    }
    /*
     * The corpus must exercise both outcomes; a parser that rejected
     * everything would otherwise look as healthy as one that accepted all.
     */
    if (executions == 0 || accepted == 0 || accepted == executions) {
        throw IllegalStateException("mutation coverage reached only one outcome")
    }
}

/* Returns whether the wire was accepted; accepted results must own their RDATA. */
@When[test]
private func dnsFuzzAcceptsOwnedMessage(wire: Array<Byte>, caseId: Int64): Bool {
    let summary = try {
        dnsParse(wire)
    } catch (_: DnsWireError) {
        return false
    }
    let records = summary.records
    if (records.size != summary.answerCount + summary.authorityCount + summary.additionalCount) {
        throw IllegalStateException("case ${caseId}: owned records do not match the counts")
    }
    /*
     * Overwrite the input, then confirm every record still returns its own
     * RDATA: a record that aliased the message would now read zeros.
     */
    let snapshots = ArrayList<Array<Byte>>()
    for (record in records) { snapshots.add(record.data()) }
    for (index in 0..wire.size) { wire[index] = 0u8 }
    for (index in 0..records.size) {
        let returned = records[index].data()
        if (!returned.isEmpty()) { returned[0] = returned[0] ^ 0xFFu8 }
        expectWire("case ${caseId} record ${index}", records[index].data(), snapshots[index])
    }
    true
}

@When[test]
private func dnsTestHeader(
    id: Int64,
    flags: Int64,
    questions: Int64,
    answers: Int64,
    authorities: Int64,
    additionals: Int64
): ArrayList<Byte> {
    let output = ArrayList<Byte>()
    dnsTestAppendU16(output, id)
    dnsTestAppendU16(output, flags)
    dnsTestAppendU16(output, questions)
    dnsTestAppendU16(output, answers)
    dnsTestAppendU16(output, authorities)
    dnsTestAppendU16(output, additionals)
    output
}

@When[test]
private func dnsTestAppendQuestion(output: ArrayList<Byte>, name: String, typeCode: Int64): Unit {
    dnsTestAppendName(output, name)
    dnsTestAppendU16(output, typeCode)
    dnsTestAppendU16(output, 1)
}

@When[test]
private func dnsTestAppendRecord(
    output: ArrayList<Byte>,
    owner: Array<Byte>,
    typeCode: Int64,
    data: Array<Byte>
): Unit {
    for (value in owner) { output.add(value) }
    dnsTestAppendU16(output, typeCode)
    dnsTestAppendU16(output, 1)
    dnsTestAppendU32(output, 60u32)
    dnsTestAppendU16(output, data.size)
    for (value in data) { output.add(value) }
}

@When[test]
private func dnsTestAppendName(output: ArrayList<Byte>, name: String): Unit {
    if (name == ".") {
        output.add(0u8)
        return
    }
    for (label in name.split(".")) {
        let bytes = label.toArray()
        output.add(UInt8(UInt64(bytes.size)))
        for (value in bytes) { output.add(value) }
    }
    output.add(0u8)
}

@When[test]
private func dnsTestAppendU16(output: ArrayList<Byte>, value: Int64): Unit {
    output.add(UInt8(UInt64((value >> 8) & 0xFF)))
    output.add(UInt8(UInt64(value & 0xFF)))
}

@When[test]
private func dnsTestAppendU32(output: ArrayList<Byte>, value: UInt32): Unit {
    output.add(UInt8(UInt64((value >> 24) & 0xFFu32)))
    output.add(UInt8(UInt64((value >> 16) & 0xFFu32)))
    output.add(UInt8(UInt64((value >> 8) & 0xFFu32)))
    output.add(UInt8(UInt64(value & 0xFFu32)))
}

@When[test]
private func dnsTestPointer(offset: Int64): Array<Byte> {
    [UInt8(UInt64(0xC0 | ((offset >> 8) & 0x3F))), UInt8(UInt64(offset & 0xFF))]
}

@When[test]
private func dnsTestTarget(record: DnsRecord): String {
    match (record.targetName) {
        case Some(value) => value
        case None => throw IllegalStateException("record target was not decoded")
    }
}

@When[test]
private func dnsTestLongLabel(length: Int64): String {
    let label = Array<Byte>(length, repeat: 0x61u8)
    String.fromUtf8(label)
}
