/*
 * Parity tests derived from Wirestack's DNS client surface at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-network.md). Each case names
 * the upstream case it answers and asserts behavior the existing Oros suite
 * does not cover: cross-family verdict merging, cache invalidation driven by
 * name-wide NXDOMAIN, a non-cacheable NXDOMAIN ending the lookup, and cache
 * namespaces keyed by search candidate.
 *
 * Changed for Oros: the transport is a scripted in-memory `DatagramSocket`, so
 * no case opens a socket or needs a nameserver, and transaction identifiers are
 * injected.
 */
package oros.net

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{Channel, spawnScoped}
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.{ManualClock, MemoryDuplex, TransferGate, TransferStep}
@When[test]
import oros.time.Clock
@When[test]
import std.collection.ArrayList
@When[test]
import std.net.{IPSocketAddress, IPv4Address, IPv6Address}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* A nameserver endpoint the fixtures answer for; no socket is ever opened. */
@When[test]
private func parityNameserver(): IPSocketAddress {
    IPSocketAddress("192.0.2.53", 53)
}

/* Deterministic transaction identifiers; no case depends on platform entropy. */
@When[test]
private class ParityFixedIds <: DnsTransactionIds {
    private var value: UInt16 = 0x2200

    public func next(): UInt16 {
        value++
        value
    }
}

/*
 * A scripted UDP endpoint. `script[index]` builds the reply to the `index`-th
 * query, saturated at the last entry; a lookup runs on the caller's thread, so
 * the cursor needs no lock.
 */
@When[test]
private class ParityDatagram <: DatagramSocket {
    private let timeSource: Clock
    private let script: Array<(Array<Byte>) -> Array<Byte>>
    private var served: Int64 = 0
    let questions = ArrayList<String>()
    private var request: Array<Byte> = Array<Byte>()

    init(script: Array<(Array<Byte>) -> Array<Byte>>, timeSource: Clock) {
        this.script = script
        this.timeSource = timeSource
    }

    public prop clock: Clock { get() { timeSource } }

    public prop localAddress: IPSocketAddress { get() { IPSocketAddress("127.0.0.1", 40020) } }

    prop servedCount: Int64 { get() { served } }

    public func sendTo(destination: IPSocketAddress, source: ByteView, options!: IOOptions): Unit {
        options.checkActive(timeSource)
        request = source.toArray()
        questions.add(dnsParse(request).questions[0].name)
    }

    public func receiveFrom(destination: Array<Byte>, options!: IOOptions): Datagram {
        options.checkActive(timeSource)
        let slot = if (served < script.size) { served } else { script.size - 1 }
        served++
        let payload = script[slot](request)
        let count = if (payload.size < destination.size) { payload.size } else { destination.size }
        for (position in 0..count) { destination[position] = payload[position] }
        Datagram(parityNameserver(), count, payload.size)
    }

    public func close(): Unit { () }
}

/* Every scripted reply fits one datagram, so the TCP retry must stay unused. */
@When[test]
private class ParityUnusedDialer <: TcpDialer {
    private let timeSource: Clock

    init(timeSource: Clock) { this.timeSource = timeSource }

    public prop clock: Clock { get() { timeSource } }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        throw IOException(IOErrorKind.Other, 0,
            causes: [IllegalStateException("a complete DNS answer must not open TCP")])
    }
}

/* The request bytes carrying this reply's flags and section counts. */
@When[test]
private func parityReplyHeader(request: Array<Byte>, responseCode: Byte, answers: Int64,
    authorities: Int64): ArrayList<Byte> {
    let reply = ArrayList<Byte>()
    for (value in request) { reply.add(value) }
    reply[2] = 0x81u8
    reply[3] = responseCode
    reply[6] = UInt8(UInt64((answers >> 8) & 0xFF))
    reply[7] = UInt8(UInt64(answers & 0xFF))
    reply[8] = UInt8(UInt64((authorities >> 8) & 0xFF))
    reply[9] = UInt8(UInt64(authorities & 0xFF))
    reply[10] = 0u8
    reply[11] = 0u8
    reply
}

/* QTYPE of the single question that ends the encoded query. */
@When[test]
private func parityQuestionType(request: Array<Byte>): Int64 {
    Int64(request[request.size - 4]) * 256 + Int64(request[request.size - 3])
}

/* Appends one name in uncompressed presentation form. */
@When[test]
private func parityAppendName(reply: ArrayList<Byte>, name: String): Unit {
    for (label in name.split(".")) {
        if (label.isEmpty()) { continue }
        let bytes = label.toArray()
        reply.add(UInt8(UInt64(bytes.size)))
        for (value in bytes) { reply.add(value) }
    }
    reply.add(0u8)
}

/* One record whose owner is the compressed question name (0xC00C). */
@When[test]
private func parityAppendRecord(reply: ArrayList<Byte>, typeCode: Int64, ttl: UInt32,
    rdata: Array<Byte>): Unit {
    for (value in [0xC0u8, 0x0Cu8]) { reply.add(value) }
    reply.add(UInt8(UInt64((typeCode >> 8) & 0xFF)))
    reply.add(UInt8(UInt64(typeCode & 0xFF)))
    for (value in [0u8, 1u8]) { reply.add(value) }
    reply.add(UInt8(UInt64((ttl >> 24) & 0xFFu32)))
    reply.add(UInt8(UInt64((ttl >> 16) & 0xFFu32)))
    reply.add(UInt8(UInt64((ttl >> 8) & 0xFFu32)))
    reply.add(UInt8(UInt64(ttl & 0xFFu32)))
    reply.add(UInt8(UInt64((rdata.size >> 8) & 0xFF)))
    reply.add(UInt8(UInt64(rdata.size & 0xFF)))
    for (value in rdata) { reply.add(value) }
}

/* One address answer for whichever family the request asked about. */
@When[test]
private func parityAddressReply(request: Array<Byte>, last: Byte, ttl!: UInt32 = 30): Array<Byte> {
    let typeCode = parityQuestionType(request)
    let data = if (typeCode == 28) { Array<Byte>(16, repeat: 1u8) } else { [192u8, 0u8, 2u8, last] }
    let reply = parityReplyHeader(request, 0x80u8, 1, 0)
    parityAppendRecord(reply, typeCode, ttl, data)
    reply.toArray()
}

/*
 * The upstream `anyFamilyRetainsAddressesWhenTheOtherFamilyFails` answer: each
 * family's fixed value, exactly as upstream drives it.
 */
@When[test]
private func parityFamilyReply(request: Array<Byte>): Array<Byte> { parityAddressReply(request, 44u8) }

/*
 * A CNAME owned by the question name plus an address record owned by the
 * target, so one reply both redirects and answers (the upstream cross-family
 * fixture shape).
 */
@When[test]
private func parityCnameWithAddressReply(request: Array<Byte>, target: String,
    address: Array<Byte>, ttl: UInt32): Array<Byte> {
    let typeCode = parityQuestionType(request)
    let reply = parityReplyHeader(request, 0x80u8, 2, 0)
    let name = ArrayList<Byte>()
    parityAppendName(name, target)
    parityAppendRecord(reply, 5, ttl, name.toArray())
    parityAppendName(reply, target)
    reply.add(UInt8(UInt64((typeCode >> 8) & 0xFF)))
    reply.add(UInt8(UInt64(typeCode & 0xFF)))
    for (value in [0u8, 1u8]) { reply.add(value) }
    reply.add(UInt8(UInt64((ttl >> 24) & 0xFFu32)))
    reply.add(UInt8(UInt64((ttl >> 16) & 0xFFu32)))
    reply.add(UInt8(UInt64((ttl >> 8) & 0xFFu32)))
    reply.add(UInt8(UInt64(ttl & 0xFFu32)))
    reply.add(UInt8(UInt64((address.size >> 8) & 0xFF)))
    reply.add(UInt8(UInt64(address.size & 0xFF)))
    for (value in address) { reply.add(value) }
    reply.toArray()
}

/* One CNAME answer; the client must follow the alias. */
@When[test]
private func parityCnameReply(request: Array<Byte>, target: String): Array<Byte> {
    let name = ArrayList<Byte>()
    parityAppendName(name, target)
    let reply = parityReplyHeader(request, 0x80u8, 1, 0)
    parityAppendRecord(reply, 5, 20u32, name.toArray())
    reply.toArray()
}

/*
 * A negative reply whose only authority record is an SOA owned by `owner`, so
 * RFC 2308 gives it a caching duration of `minimum` seconds; zero makes it
 * non-cacheable.
 */
@When[test]
private func parityNegativeReply(request: Array<Byte>, nxdomain: Bool, minimum: UInt32,
    owner!: String): Array<Byte> {
    let reply = parityReplyHeader(request, if (nxdomain) { 0x83u8 } else { 0x80u8 }, 0, 1)
    parityAppendName(reply, owner)
    for (value in [0u8, 6u8, 0u8, 1u8, 0u8, 0u8, 0u8]) { reply.add(value) }
    reply.add(if (minimum == 0) { 0u8 } else { 60u8 })
    /* RDATA: root MNAME, root RNAME (2 bytes) then five 32-bit fields. */
    for (value in [0u8, 22u8, 0u8, 0u8]) { reply.add(value) }
    for (value in [0u8, 0u8, 0u8, 1u8, 0u8, 0u8, 0u8, 2u8,
        0u8, 0u8, 0u8, 3u8, 0u8, 0u8, 0u8, 4u8]) { reply.add(value) }
    reply.add(UInt8(UInt64((minimum >> 24) & 0xFFu32)))
    reply.add(UInt8(UInt64((minimum >> 16) & 0xFFu32)))
    reply.add(UInt8(UInt64((minimum >> 8) & 0xFFu32)))
    reply.add(UInt8(UInt64(minimum & 0xFFu32)))
    reply.toArray()
}

/* A bare NXDOMAIN: no answer records and no SOA, so nothing is cacheable. */
@When[test]
private func parityBareNxdomain(request: Array<Byte>): Array<Byte> {
    parityReplyHeader(request, 0x83u8, 0, 0).toArray()
}

/* NODATA: NOERROR with no records, so the family has no answer. */
@When[test]
private func parityNoData(request: Array<Byte>): Array<Byte> {
    parityReplyHeader(request, 0x80u8, 0, 0).toArray()
}

/* SERVFAIL: a temporary failure attributable to the nameserver. */
@When[test]
private func parityServfail(request: Array<Byte>): Array<Byte> {
    parityReplyHeader(request, 0x82u8, 0, 0).toArray()
}

@When[test]
private func parityReasonIs(error: DnsError, expected: DnsResolveReason): Bool {
    match ((error.reason, expected)) {
        case (DnsResolveReason.NameNotFound, DnsResolveReason.NameNotFound) => true
        case (DnsResolveReason.NoData, DnsResolveReason.NoData) => true
        case (DnsResolveReason.TemporaryFailure, DnsResolveReason.TemporaryFailure) => true
        case (DnsResolveReason.SystemFailure, DnsResolveReason.SystemFailure) => true
        case (DnsResolveReason.Cancelled, DnsResolveReason.Cancelled) => true
        case (DnsResolveReason.TimedOut, DnsResolveReason.TimedOut) => true
        case (DnsResolveReason.Closed, DnsResolveReason.Closed) => true
        case (DnsResolveReason.InvalidName, DnsResolveReason.InvalidName) => true
        case _ => false
    }
}

/* One client over a scripted transport for a single case's lifetime. */
@When[test]
private func parityClient(script: Array<(Array<Byte>) -> Array<Byte>>, clock: Clock,
    policy!: DnsNamePolicy = DnsNamePolicy()): (DnsClient, ParityDatagram) {
    let socket = ParityDatagram(script, clock)
    let config = DnsClientConfig(nameservers: [parityNameserver()], namePolicy: policy, attempts: 1)
    (DnsClient(config: config, udp: { _ => socket }, tcp: ParityUnusedDialer(clock),
        ids: ParityFixedIds(), clock: clock), socket)
}

// Hold one real transfer at admission without making DNS close wait on a test latch.
@When[test]
private class WaitingDnsSocket <: DatagramSocket {
    private let wire: MemoryDuplex
    init(wire: MemoryDuplex) { this.wire = wire }
    public prop clock: Clock { get() { wire.clock } }
    public prop localAddress: IPSocketAddress { get() { IPSocketAddress("192.0.2.2", 40022) } }
    public func sendTo(_: IPSocketAddress, source: ByteView, options!: IOOptions): Unit {
        if (wire.write(source, options: options) != source.size) { throw IllegalStateException("partial query") }
    }
    public func receiveFrom(destination: Array<Byte>, options!: IOOptions): Datagram {
        let count = wire.read(destination, options: options)
        Datagram(parityNameserver(), count, count)
    }
    public func close(): Unit { wire.close() }
}

@When[test]
@Test
class ResolverSelectionParityTest {
    /*
     * Upstream `anyFamilyRetainsAddressesWhenTheOtherFamilyFails`
     * (src/net/dns_client_test.cj). One family returns SERVFAIL or FORMERR while
     * the other answers: the lookup keeps the live family's single address, and
     * with attempts pinned to one a retry would show up as a third packet.
     */
    @TestCase
    func anyFamilyRetainsAddressesWhenTheOtherFamilyFails(): Unit {
        for (failingType in [1, 28]) {
            let clock = ManualClock()
            let (client, socket) = parityClient([
                { request => if (parityQuestionType(request) == failingType) {
                    if (failingType == 1) { parityServfail(request) }
                    else { parityReplyHeader(request, 0x81u8, 0, 0).toArray() }
                } else {
                    parityFamilyReply(request)
                } }
            ], clock)
            try {
                let lookup = client.resolveName("family.parity.test")
                @Expect(lookup.addresses.size, 1)
                if (failingType == 1) {
                    @Assert(lookup.addresses[0] ==
                        IPv6Address.readBigEndian(Array<Byte>(16, repeat: 1u8)))
                } else {
                    @Assert(lookup.addresses[0] ==
                        IPv4Address.readBigEndian([192u8, 0u8, 2u8, 44u8]))
                }
                @Expect(socket.servedCount, 2)
            } finally {
                client.close()
            }
        }
    }

    /*
     * Upstream `nxdomainInvalidatesVisitedTargetsAndOtherCachedAliases`
     * (src/net/dns_client_test.cj). A cached address for `target.test` must be
     * dropped when an alias chain that visited `target.test` ends in NXDOMAIN,
     * so the next lookup of `target.test` goes back to the wire.
     */
    @TestCase
    func nxdomainInvalidatesVisitedAliasTargets(): Unit {
        for (inlineNegative in [true, false]) { verifyAliasInvalidation(inlineNegative) }
    }

    private func verifyAliasInvalidation(inlineNegative: Bool): Unit {
        let names = ["target.test", "middle.test", "other.test"]
        let quiet = { request: Array<Byte> => parityNoData(request) }
        let script = ArrayList<(Array<Byte>) -> Array<Byte>>()
        for (i in 1..=2) {
            let last = UInt8(i)
            script.add({ request => parityAddressReply(request, last) })
            script.add(quiet)
        }
        script.add({ request => parityCnameWithAddressReply(request, "target.test", [192u8, 0, 2, 3], 30u32) })
        script.add(quiet)
        // Miss A for alias.test so the denial crosses from AAAA to cached A.
        script.add(quiet)
        script.add({ request =>
            @Assert(parityQuestionType(request), 28)
            parityCnameReply(request, "middle.test")
        })
        script.add({ request =>
            @Assert(parityQuestionType(request), 28)
            let reply = parityCnameReply(request, "target.test")
            if (inlineNegative) { reply[3] = 0x83u8 }
            reply
        })
        if (!inlineNegative) {
            script.add({ request =>
                @Assert(parityQuestionType(request), 28)
                parityBareNxdomain(request)
            })
        }
        for (_ in names) {
            script.add({ request => parityAddressReply(request, 99u8) })
            script.add(quiet)
        }
        let (client, socket) = parityClient(script.toArray(), ManualClock())
        try {
            for (index in 0..names.size) {
                let answer = client.resolveName(names[index])
                @Expect(answer.addresses[0].toString(), "192.0.2.${index + 1}")
            }
            let denied = @AssertThrows[DnsError](client.resolveName("alias.test"))
            @Expect(parityReasonIs(denied, DnsResolveReason.NameNotFound))
            for (name in names) {
                let refreshed = client.resolveName(name)
                @Expect(!refreshed.servedFromCache && refreshed.addresses[0].toString() == "192.0.2.99")
            }
            @Expect(socket.servedCount, script.size)
        } finally { client.close() }
    }

    /*
     * Upstream `everyNxdomainInvalidatesPreviouslyCachedAddresses`
     * (src/net/dns_client_test.cj). A name-wide NXDOMAIN whose SOA minimum is
     * zero cannot be cached, but it must still purge the name's earlier
     * positive entry, so the following lookup repopulates from the wire. Oros
     * asks both families in one lookup, so the NXDOMAIN arrives on the family
     * whose quiet NODATA was never cached.
     */
    @TestCase
    func nonCacheableNxdomainStillInvalidatesCachedAddresses(): Unit {
        let clock = ManualClock()
        let (client, socket) = parityClient([
            { request => parityAddressReply(request, 1u8) },
            { request => parityNoData(request) },
            { request => parityBareNxdomain(request) },
            { request => parityAddressReply(request, 2u8) },
            { request => parityNoData(request) },
            { request => parityNegativeReply(request, true, 0u32, owner: "test") },
            { request => parityAddressReply(request, 3u8) },
            { request => parityNoData(request) }
        ], clock)
        try {
            let first = client.resolveName("invalidate.test")
            @Expect(first.addresses.size, 1)
            @Expect(first.addresses[0].toString(), "192.0.2.1")
            @Expect(socket.servedCount, 2)
            let denied = @AssertThrows[DnsError](client.resolveName("invalidate.test"))
            @Expect(parityReasonIs(denied, DnsResolveReason.NameNotFound))
            @Expect(socket.servedCount, 3)
            let refreshed = client.resolveName("invalidate.test")
            @Expect(refreshed.addresses.size, 1)
            @Expect(refreshed.addresses[0].toString(), "192.0.2.2")
            @Expect(refreshed.servedFromCache, false)
            @Expect(socket.servedCount, 5)
            let zero = @AssertThrows[DnsError](client.resolveName("invalidate.test"))
            @Expect(parityReasonIs(zero, DnsResolveReason.NameNotFound))
            @Expect(socket.servedCount, 6)
            let latest = client.resolveName("invalidate.test")
            @Assert(latest.addresses.size, 1)
            @Expect(latest.addresses[0].toString(), "192.0.2.3")
            @Expect(!latest.servedFromCache && socket.servedCount == 8)
        } finally {
            client.close()
        }
    }

    /*
     * Upstream `noncacheableNxdomainStopsOtherFamilyQueries`
     * (src/net/dns_client_test.cj). A bare NXDOMAIN is a definitive name-wide
     * verdict: the second family is not queried in the same lookup, and with no
     * cacheable minimum the name is asked again on a later lookup.
     */
    @TestCase
    func bareNxdomainStopsTheSecondFamilyQuery(): Unit {
        let clock = ManualClock()
        let (client, socket) = parityClient([
            { request => parityBareNxdomain(request) },
            { request => parityNoData(request) },
            { request => parityFamilyReply(request) }
        ], clock)
        try {
            let denied = @AssertThrows[DnsError](client.resolveName("uncached.parity.test"))
            @Expect(parityReasonIs(denied, DnsResolveReason.NameNotFound))
            @Expect(socket.servedCount, 1)
            let later = client.resolveName("uncached.parity.test")
            @Expect(later.addresses.size, 1)
            @Expect(later.addresses[0] == IPv6Address.readBigEndian(Array<Byte>(16, repeat: 1u8)))
            @Expect(later.servedFromCache, false)
            @Expect(socket.servedCount, 3)
        } finally {
            client.close()
        }
    }

    /*
     * Upstream `crossFamilyConflictsRetainTheLivePeerAlongsideCachedResults`
     * (src/net/dns_client_test.cj). The families resolve to different canonical
     * names. The first conflict is attributable to the family that was still on
     * the wire; once that answer is cached too, a repeated conflict has no live
     * peer to blame.
     */
    @TestCase
    func crossFamilyConflictsRetainTheLivePeerAlongsideCachedResults(): Unit {
        for (cacheV4 in [true, false]) { verifyFamilyConflict(cacheV4) }
    }

    private func verifyFamilyConflict(cacheV4: Bool): Unit {
        let ipv4 = { request: Array<Byte> => parityCnameWithAddressReply(request, "v4.test",
            [192u8, 0u8, 2u8, 81u8], 30u32) }
        let ipv6 = { request: Array<Byte> => parityCnameWithAddressReply(request, "v6.test",
            Array<Byte>(16, repeat: 1u8), 30u32) }
        let quiet = { request: Array<Byte> => parityNoData(request) }
        let (client, socket) = parityClient(if (cacheV4) { [ipv4, quiet, ipv6] } else { [quiet, ipv6, ipv4] },
            ManualClock())
        try {
            let cached = client.resolveName("split.parity.test")
            @Assert(cached.addresses.size, 1)
            if (cacheV4) {
                @Expect(cached.addresses[0].toString(), "192.0.2.81")
                @Expect(cached.canonicalHost, "v4.test")
            } else {
                @Expect(cached.addresses[0] == IPv6Address.readBigEndian(Array<Byte>(16, repeat: 1u8)))
                @Expect(cached.canonicalHost, "v6.test")
            }
            @Expect(socket.servedCount, 2)
            let first = @AssertThrows[DnsError](client.resolveName("split.parity.test"))
            @Expect(parityReasonIs(first, DnsResolveReason.SystemFailure))
            @Expect(first.nameserver, Some(parityNameserver()))
            @Expect(socket.servedCount, 3)
            let repeated = @AssertThrows[DnsError](client.resolveName("split.parity.test"))
            @Expect(parityReasonIs(repeated, DnsResolveReason.SystemFailure))
            @Expect(repeated.nameserver.isNone(), true)
            @Expect(socket.servedCount, 3)
        } finally {
            client.close()
        }
    }

    /*
     * Upstream `nameWideNegativeOverridesEarlierFamilyFailure`
     * (src/net/dns_client_test.cj). The A query is refused temporarily while the
     * AAAA query returns a cacheable name-wide NXDOMAIN, which must win. The
     * first failure names the responding server; the repeat is a cache hit and
     * therefore names none.
     */
    @TestCase
    func nameWideNegativeOverridesEarlierFamilyFailure(): Unit {
        let clock = ManualClock()
        let (client, socket) = parityClient([
            { request => parityServfail(request) },
            { request => parityNegativeReply(request, true, 20u32, owner: "test") }
        ], clock)
        try {
            let first = @AssertThrows[DnsError](client.resolveName("definitive.parity.test"))
            @Expect(parityReasonIs(first, DnsResolveReason.NameNotFound))
            @Expect(first.nameserver, Some(parityNameserver()))
            @Expect(socket.servedCount, 2)
            let cached = @AssertThrows[DnsError](client.resolveName("definitive.parity.test"))
            @Expect(parityReasonIs(cached, DnsResolveReason.NameNotFound))
            @Expect(cached.nameserver.isNone(), true)
            @Expect(cached.servedFromCache, true)
            @Expect(socket.servedCount, 2)
        } finally {
            client.close()
        }
    }

    @TestCase
    func boundedAdmissionRejectsExcessAndCloseWakesQueuedCallers(): Unit {
        spawnScoped {
            let clock = ManualClock()
            let gate = TransferGate(capacity: 1)
            let (wire, peer) = MemoryDuplex.pair(clock: clock, readSteps: [TransferStep.Delay(gate)])
            let client = DnsClient(config: DnsClientConfig(nameservers: [parityNameserver()], attempts: 1),
                udp: { _ => WaitingDnsSocket(wire) }, tcp: ParityUnusedDialer(clock),
                ids: ParityFixedIds(), clock: clock, workerCount: 1, queueCapacity: 1)
            let completed = Channel<DnsError>(4)
            try {
                let active = spawnScoped { @AssertThrows[DnsError](client.query("active.test", DnsRecordType.A)) }
                gate.awaitPending(1, clock)
                let first = client.resourceSnapshot()
                @Expect(first.isLive && first.activeQueries == 1 && first.queuedQueries == 0 && first.runningWork == 1)
                let pending = Array(4, { index =>
                    spawnScoped {
                        let error = @AssertThrows[DnsError](client.query("queue-${index}.test", DnsRecordType.A))
                        completed.send(error)
                    }
                })
                for (_ in 0..3) {
                    let refused = completed.receive().getOrThrow()
                    @Expect(parityReasonIs(refused, DnsResolveReason.TemporaryFailure) && refused.nameserver.isNone())
                }
                let full = client.resourceSnapshot()
                @Expect(full.ownerId == first.ownerId && full.activeQueries == 2 && full.runningWork == 1)
                @Expect(full.queuedQueries == 1 && full.rejectedQueries == 3 && full.cacheEntries == 0)
                client.close()
                @Expect(parityReasonIs(active.await(), DnsResolveReason.Cancelled))
                let waiting = completed.receive().getOrThrow()
                @Expect(parityReasonIs(waiting, DnsResolveReason.Closed) && waiting.nameserver.isNone())
                for (task in pending) { task.await() }
                @Expect(gate.pendingCount == 0 && clock.pending == 0 && wire.isClosed())
                let last = client.resourceSnapshot()
                @Expect(!last.isLive && last.ownerId == first.ownerId && last.rejectedQueries == 3)
                @Expect(last.activeQueries == 0 && last.queuedQueries == 0 && last.runningWork == 0)
                @Expect(last.sampledAt >= full.sampledAt && client.resourceSnapshot().sampledAt == last.sampledAt)
            } finally { client.close(); wire.abort(); peer.abort(); completed.close() }
        }.await()
    }

    @TestCase
    func latePositiveAndNegativeResultsStayInTheirOriginalNamespaces(): Unit {
        for (negative in [true, false]) {
            let entered = Channel<Bool>(1)
            let resume = Channel<Bool>(1)
            let clock = ManualClock()
            let (old, oldWire) = parityClient([{ request =>
                entered.send(true)
                let _ = resume.receive()
                if (negative) { parityNegativeReply(request, true, 12u32, owner: "test") }
                else { parityAddressReply(request, 1u8) }
            }, parityNoData], clock)
            let (next, nextWire) = parityClient([{ request => parityAddressReply(request, 2u8) },
                { request => parityNegativeReply(request, false, 12u32, owner: "test") }], clock)
            let pending = spawnScoped {
                if (negative) {
                    let denied = @AssertThrows[DnsError](old.resolveName("namespace.test."))
                    parityReasonIs(denied, DnsResolveReason.NameNotFound)
                } else { old.resolveName("namespace.test.").addresses[0].toString() == "192.0.2.1" }
            }
            try {
                @Assert(entered.receive().getOrThrow())
                let fresh = next.resolveName("namespace.test.")
                @Expect(fresh.addresses[0].toString(), "192.0.2.2")
                @Assert(fresh.expiresAt.isSome())
                clock.advance(Duration.second)
                resume.close()
                @Expect(pending.await())
                let retained = next.resolveName("namespace.test.")
                @Expect(retained.servedFromCache && retained.expiresAt == fresh.expiresAt)
                @Expect(retained.addresses, fresh.addresses)
                @Expect(nextWire.servedCount, 2)
                @Expect(oldWire.servedCount, if (negative) { 1 } else { 2 })
            } finally { resume.close(); old.close(); next.close() }
        }
    }

    @TestCase
    func snapshotBoundsRejectOverflowAndSaturateOnlyCapacityRefusals(): Unit {
        let source = ResolverObservation()
        let _ = @AssertThrows[IllegalArgumentException](source.sample(Int64.Max, Int64.Max, 1, 0))
        let _ = @AssertThrows[IllegalArgumentException](source.sample(1, -1, 1, 0))
        let _ = @AssertThrows[IllegalArgumentException](source.sample(0, 0, 0, -1))
        source.rejections = Int64.Max - 1
        source.recordRejection()
        source.recordRejection()
        let full = source.sample(65536, 65504, 32, 0)
        @Expect(full.activeQueries == 65536 && full.runningWork == 32 && full.queuedQueries == 65504)
        @Expect(full.rejectedQueries, Int64.Max)
    }

    @TestCase
    func cacheObservationCountsRetainedEntriesAndFreezesAfterDrain(): Unit {
        let clock = ManualClock()
        let (client, wire) = parityClient([{ packet => parityAddressReply(packet, 55u8) }, parityNoData], clock)
        try {
            let initial = client.resourceSnapshot()
            let first = client.resolveName("sample.test")
            let cached = client.resourceSnapshot()
            @Expect(cached.isLive && cached.cacheEntries == 1 && cached.activeQueries == 0)
            @Expect(cached.ownerId == initial.ownerId && cached.rejectedQueries == 0)
            @Expect(client.resolveName("sample.test").expiresAt == first.expiresAt && wire.servedCount == 3)
            client.close()
            let frozen = client.resourceSnapshot()
            @Expect(!frozen.isLive && frozen.cacheEntries == 0 && frozen.sampledAt >= cached.sampledAt)
            client.close()
            @Expect(client.resourceSnapshot().sampledAt == frozen.sampledAt)
        } finally { client.close() }
    }

    @TestCase
    func searchPolicyUpdatesUseFreshCacheKeysWithoutChangingOldSnapshot(): Unit {
        let clock = ManualClock()
        let (old, oldWire) = searchClient("old.test", 1u8, clock)
        let (next, nextWire) = searchClient("new.test", 2u8, clock)
        try {
            @Expect(old.resolveName("service").canonicalHost, "service.old.test")
            @Expect(next.resolveName("service").canonicalHost, "service.new.test")
            let first = old.resolveName("service")
            let second = next.resolveName("service")
            @Expect(first.servedFromCache && second.servedFromCache)
            @Expect(first.addresses[0].toString(), "192.0.2.1")
            @Expect(second.addresses[0].toString(), "192.0.2.2")
            @Expect(oldWire.questions.toArray(), ["service.old.test", "service.old.test"])
            @Expect(nextWire.questions.toArray(), ["service.new.test", "service.new.test"])
        } finally { old.close(); next.close() }
    }

    private func searchClient(suffix: String, last: Byte, clock: Clock): (DnsClient, ParityDatagram) {
        parityClient([{ request => parityAddressReply(request, last) },
            { request => parityNegativeReply(request, false, 12u32, owner: suffix) }],
            clock, policy: DnsNamePolicy(searchDomains: [suffix]))
    }

    /*
     * Upstream `searchPolicyUpdatesUseFreshCacheKeysWithoutChangingOldSnapshot`
     * (src/net/dns_client_test.cj), reduced to what one immutable policy can
     * show: each search candidate owns its cache namespace. The suffix
     * candidate's cacheable NXDOMAIN must not mask the absolute candidate, and
     * the repeat is answered from cache without resending anything.
     */
    @TestCase
    func searchCandidatesKeepSeparateCacheNamespaces(): Unit {
        let clock = ManualClock()
        let (client, socket) = parityClient([
            { request => parityNegativeReply(request, true, 10u32, owner: "corp.parity") },
            { request => parityAddressReply(request, 7u8) },
            { request => parityAddressReply(request, 9u8) }
        ], clock, policy: DnsNamePolicy(searchDomains: ["corp.parity"]))
        try {
            let first = client.resolveName("svc")
            @Expect(first.addresses.size, 2)
            @Expect(first.addresses[0].toString(), "192.0.2.7")
            @Expect(first.servedFromCache, false)
            @Expect(socket.servedCount, 3)
            let second = client.resolveName("svc")
            @Expect(second.addresses.size, 2)
            @Expect(second.addresses[0].toString(), "192.0.2.7")
            @Expect(second.servedFromCache, true)
            @Expect(second.nameserver.isNone(), true)
            @Expect(socket.servedCount, 3)
        } finally {
            client.close()
        }
    }
}
