/*
 * Regression tests for the bounded DNS client, adapted from Wirestack
 * `src/net/dns_client_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-network.md).
 *
 * Changed for Oros: the transports are the public Oros `DatagramSocket` and
 * `TcpDialer` interfaces, so the UDP fixture is a scripted datagram endpoint on
 * the caller's clock and the TCP fixture is a real `ProviderEngine` duplex
 * stream. Transaction identifiers are injected, so no case depends on platform
 * entropy. The upstream cases for identity filtering, truncation fallback,
 * retry attribution, negative caching and admission are kept; the injected
 * fallback is exercised only where the caller selects it.
 */
package oros.net

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, EngineLimits, IOErrorKind, IOException,
    IOOptions, OperationRequest, ProviderBinding, ProviderEngine, ProviderHost, StreamViews}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.collection.ArrayList
@When[test]
import std.env.getVariable
@When[test]
import std.fs.{Directory, File, removeIfExists}
@When[test]
import std.net.{IPAddress, IPSocketAddress, IPv6Address}
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* ---- shared fixtures ---- */

@When[test]
private func dnsServer(port!: UInt16 = 53): IPSocketAddress {
    IPSocketAddress("192.0.2.53", port)
}

/* Deterministic identifiers; every fixture avoids a real nameserver. */
@When[test]
private class DnsFixedIds <: DnsTransactionIds {
    private let ids: Array<UInt16>
    private var nextIndex: Int64 = 0

    init(ids!: Array<UInt16> = [0x1234u16]) {
        this.ids = ids
    }

    public func next(): UInt16 {
        let value = ids[nextIndex % ids.size]
        nextIndex++
        value
    }
}

/* One scripted UDP exchange: `reply` sees the query and returns the answer. */
@When[test]
private class DnsScriptedDatagram <: DatagramSocket {
    private let gate = Monitor()
    private let reply: (Array<Byte>, Int64) -> Array<Byte>
    private let peer: (Int64) -> IPSocketAddress
    private var exchanges: Int64 = 0
    private let timeSource: Clock
    private var sent: Int64 = 0
    private var closed = false
    /* The bytes of the last query, so the fixture can answer it. */
    private var request: Array<Byte> = Array<Byte>()

    init(reply: (Array<Byte>, Int64) -> Array<Byte>, timeSource!: Clock,
        peer!: IPSocketAddress = dnsServer()) {
        this.reply = reply
        this.timeSource = timeSource
        this.peer = { _ => peer }
    }

    init(reply: (Array<Byte>, Int64) -> Array<Byte>, timeSource!: Clock,
        sourceOf!: (Int64) -> IPSocketAddress) {
        this.reply = reply
        this.timeSource = timeSource
        this.peer = sourceOf
    }

    public prop clock: Clock { get() { timeSource } }

    public prop localAddress: IPSocketAddress { get() { IPSocketAddress("127.0.0.1", 40000) } }

    prop sentCount: Int64 { get() { synchronized(gate) { sent } } }

    prop isClosed: Bool { get() { synchronized(gate) { closed } } }

    public func sendTo(destination: IPSocketAddress, source: ByteView, options!: IOOptions): Unit {
        synchronized(gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
            sent++
            request = source.toArray()
        }
        options.checkActive(timeSource)
    }

    public func receiveFrom(destination: Array<Byte>, options!: IOOptions): Datagram {
        options.checkActive(timeSource)
        let (payload, source, index) = synchronized(gate) {
            let seen = exchanges
            exchanges++
            (reply(request.clone(), seen), peer(seen), seen)
        }
        let count = if (payload.size < destination.size) { payload.size } else { destination.size }
        for (position in 0..count) { destination[position] = payload[position] }
        Datagram(source, count, payload.size)
    }

    public func close(): Unit { synchronized(gate) { closed = true } }
}

/* A real stop waiter: close must notify the submitted receive and join it. */
@When[test]
private class DnsBlockingDatagram <: DatagramSocket {
    private let gate = Monitor()
    private let timeSource: Clock
    private var released = false
    private var entered = false
    func waitEntered(): Unit { synchronized(gate) { while (!entered) { gate.wait() } } }
    func wasReleased(): Bool { synchronized(gate) { released } }

    init(timeSource!: Clock) {
        this.timeSource = timeSource
    }

    public prop clock: Clock { get() { timeSource } }

    public prop localAddress: IPSocketAddress { get() { IPSocketAddress("127.0.0.1", 40001) } }

    public func sendTo(destination: IPSocketAddress, source: ByteView, options!: IOOptions): Unit { () }

    public func receiveFrom(destination: Array<Byte>, options!: IOOptions): Datagram {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                entered = true
                gate.notifyAll()
                while (!released) {
                    options.checkActive(clock)
                    gate.wait()
                }
            }
            throw IOException(IOErrorKind.Closed, 0)
        })
    }

    public func close(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

/* One engine binding that records writes and replays a fixed answer. */
@When[test]
private class DnsStreamBinding <: ProviderBinding {
    private let gate = Monitor()
    private let writes = ArrayList<Byte>()
    private let answer: Array<Byte>
    private var answerOffset: Int64 = 0

    init(answer: Array<Byte>) {
        this.answer = answer
    }

    public func attach(host: ProviderHost): AttachedProvider {
        DnsStreamAdapter(host, this)
    }

    func record(source: ByteView): Unit {
        synchronized(gate) {
            for (index in 0..source.size) { writes.add(source[index]) }
        }
    }

    func written(): Array<Byte> {
        synchronized(gate) { writes.toArray() }
    }

    func take(destination: Array<Byte>, capacity: Int64): Int64 {
        synchronized(gate) {
            var count = capacity
            if (count > answer.size - answerOffset) { count = answer.size - answerOffset }
            for (index in 0..count) { destination[index] = answer[answerOffset + index] }
            answerOffset += count
            count
        }
    }

    func remaining(): Int64 {
        synchronized(gate) { answer.size - answerOffset }
    }
}

@When[test]
private class DnsStreamAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: DnsStreamBinding

    init(host: ProviderHost, owner: DnsStreamBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case OperationRequest.WriteSeq(source) =>
                owner.record(source)
                /* Data requests are decided before publication; publishing a
                 * bare completion leaves the Direct caller waiting forever. */
                let decided = host.decideBeforeDelegation(admitted.admission,
                    Completion(0, transferred: source.size, value: source.size))
                host.publish(admitted.admission, decided, true)
            case OperationRequest.ReadSeq(destination, capacity) =>
                let count = owner.take(destination, capacity)
                let decided = host.decideBeforeDelegation(admitted.admission,
                    Completion(0, transferred: count, value: count))
                host.publish(admitted.admission, decided, true)
            case _ => host.publish(admitted.admission, Completion(0), true)
        }
    }

    public func shutdown(): Unit { () }
}

/* A dialer yielding one engine-backed duplex stream. */
@When[test]
private class DnsStreamDialer <: TcpDialer {
    private let engine: ProviderEngine
    private let binding: DnsStreamBinding
    private let timeSource: Clock
    private let gate = Monitor()
    private var connects: Int64 = 0

    init(engine: ProviderEngine, binding: DnsStreamBinding, timeSource!: Clock) {
        this.engine = engine
        this.binding = binding
        this.timeSource = timeSource
    }

    public prop clock: Clock { get() { timeSource } }

    prop connectCount: Int64 { get() { synchronized(gate) { connects } } }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        synchronized(gate) { connects++ }
        let views: StreamViews = engine.bindStream(binding,
            CapabilitySet(CapabilitySet.StreamDuplexOperations, 64, 4096))
        TcpConnection(IPSocketAddress("127.0.0.1", 50000), peer, views)
    }
}

/* A resolver that records that it ran, for the explicit fallback. */
@When[test]
private class DnsFallbackResolver <: Resolver {
    let calls = AtomicInt64(0)
    private let timeSource: Clock

    init(timeSource!: Clock) {
        this.timeSource = timeSource
    }

    public prop clock: Clock { get() { timeSource } }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        calls.fetchAdd(1)
        [IPSocketAddress("198.51.100.9", port)]
    }
}

/* ---- DNS wire fixtures ---- */

@When[test]
private func dnsAnswer(request: Array<Byte>, address: Byte, ttl!: UInt32 = 30): Array<Byte> {
    let response = ArrayList<Byte>()
    for (value in request) { response.add(value) }
    response[2] = 0x81u8
    response[3] = 0x80u8
    response[6] = 0u8
    response[7] = 1u8
    response[8] = 0u8
    response[9] = 0u8
    response[10] = 0u8
    response[11] = 0u8
    for (value in [0xC0u8, 0x0Cu8, 0u8, 1u8, 0u8, 1u8]) { response.add(value) }
    response.add(UInt8(UInt64((ttl >> 24) & 0xFF)))
    response.add(UInt8(UInt64((ttl >> 16) & 0xFF)))
    response.add(UInt8(UInt64((ttl >> 8) & 0xFF)))
    response.add(UInt8(UInt64(ttl & 0xFF)))
    for (value in [0u8, 4u8, 192u8, 0u8, 2u8, address]) { response.add(value) }
    response.toArray()
}

@When[test]
private func dnsTruncatedAnswer(request: Array<Byte>): Array<Byte> {
    let response = ArrayList<Byte>()
    for (value in request) { response.add(value) }
    response[2] = 0x83u8
    response[3] = 0x80u8
    response[6] = 0u8
    response[7] = 1u8
    response[8] = 0u8
    response[9] = 0u8
    response[10] = 0u8
    response[11] = 0u8
    response.toArray()
}

/* An NXDOMAIN or NODATA answer with one SOA authority record. */
@When[test]
private func dnsNegative(request: Array<Byte>, nxdomain: Bool, minimum!: UInt32 = 5,
    soaTtl!: UInt32 = 60): Array<Byte> {
    let response = ArrayList<Byte>()
    for (value in request) { response.add(value) }
    response[2] = 0x81u8
    response[3] = if (nxdomain) { 0x83u8 } else { 0x80u8 }
    response[6] = 0u8
    response[7] = 0u8
    response[8] = 0u8
    response[9] = 1u8
    response[10] = 0u8
    response[11] = 0u8
    for (value in [0xC0u8, 0x0Cu8, 0u8, 6u8, 0u8, 1u8]) { response.add(value) }
    response.add(UInt8(UInt64((soaTtl >> 24) & 0xFF)))
    response.add(UInt8(UInt64((soaTtl >> 16) & 0xFF)))
    response.add(UInt8(UInt64((soaTtl >> 8) & 0xFF)))
    response.add(UInt8(UInt64(soaTtl & 0xFF)))
    /* RDATA length 22: one root MNAME/RNAME plus five UInt32 fields. */
    for (value in [0u8, 22u8, 0u8, 0u8]) { response.add(value) }
    for (value in [0u8, 0u8, 0u8, 1u8, 0u8, 0u8, 0u8, 2u8,
        0u8, 0u8, 0u8, 3u8, 0u8, 0u8, 0u8, 4u8]) { response.add(value) }
    response.add(UInt8(UInt64((minimum >> 24) & 0xFF)))
    response.add(UInt8(UInt64((minimum >> 16) & 0xFF)))
    response.add(UInt8(UInt64((minimum >> 8) & 0xFF)))
    response.add(UInt8(UInt64(minimum & 0xFF)))
    response.toArray()
}

@When[test]
private func dnsFramed(message: Array<Byte>): Array<Byte> {
    let frame = ArrayList<Byte>()
    frame.add(UInt8(UInt64((message.size >> 8) & 0xFF)))
    frame.add(UInt8(UInt64(message.size & 0xFF)))
    for (value in message) { frame.add(value) }
    frame.toArray()
}

/*
 * The upstream `malformedMatchingResponseAndUnrelatedSectionsCannotPoisonCache`
 * fixture: the header declares one answer and one additional, the answer owner
 * is an unrelated name and the queried name appears only in the additional
 * section. The answer record carries the queried record type, so it would be a
 * usable answer if its owner matched; a resolver that scans additional records
 * to satisfy the query would accept the additional address instead.
 */
@When[test]
private func dnsCrossedSections(request: Array<Byte>, queried: String,
    unrelated: String, address: Byte): Array<Byte> {
    let response = ArrayList<Byte>()
    for (value in request) { response.add(value) }
    response[2] = 0x81u8
    response[3] = 0x80u8
    response[6] = 0u8
    response[7] = 1u8
    response[8] = 0u8
    response[9] = 0u8
    response[10] = 0u8
    response[11] = 1u8
    let typeCode = Int64(request[request.size - 4]) * 256 + Int64(request[request.size - 3])
    let appendName = { name: String =>
        for (label in name.split(".")) {
            let bytes = label.toArray()
            response.add(UInt8(UInt64(bytes.size)))
            for (value in bytes) { response.add(value) }
        }
        response.add(0u8)
    }
    let appendRecord = { owner: String, last: Byte =>
        appendName(owner)
        response.add(UInt8(UInt64((typeCode >> 8) & 0xFF)))
        response.add(UInt8(UInt64(typeCode & 0xFF)))
        for (value in [0u8, 1u8, 0u8, 0u8, 0u8, 30u8]) { response.add(value) }
        let data = if (typeCode == 28) {
            Array<Byte>(16, repeat: 0u8)
        } else {
            [0u8, 0u8, 0u8, 0u8]
        }
        let sized = data.clone()
        if (sized.size == 16) { sized[15] = last } else { sized[3] = last }
        response.add(UInt8(UInt64((sized.size >> 8) & 0xFF)))
        response.add(UInt8(UInt64(sized.size & 0xFF)))
        for (value in sized) { response.add(value) }
    }
    /* Answer section: the queried type, but an unrelated owner. */
    appendRecord(unrelated, 9u8)
    /* Additional section: the queried owner, whose address must not be used. */
    appendRecord(queried, address)
    response.toArray()
}

/* A validated reply with no records, used for the family that is not being
 * exercised so the other family's answer decides the lookup. */
@When[test]
private func dnsEmptyAnswer(request: Array<Byte>): Array<Byte> {
    let response = ArrayList<Byte>()
    for (value in request) { response.add(value) }
    response[2] = 0x81u8
    response[3] = 0x80u8
    response[6] = 0u8
    response[7] = 0u8
    response[8] = 0u8
    response[9] = 0u8
    response[10] = 0u8
    response[11] = 0u8
    response.toArray()
}

/* A matching header and question that declare one answer and carry none: the
 * full decode fails after a positive identity match, which ends the attempt
 * with the exact codec exception instead of exhausting the packet budget. */
@When[test]
private func dnsDeclaredAnswerOnly(request: Array<Byte>): Array<Byte> {
    let response = ArrayList<Byte>()
    for (value in request) { response.add(value) }
    response[2] = 0x81u8
    response[3] = 0x80u8
    response[6] = 0u8
    response[7] = 1u8
    response[8] = 0u8
    response[9] = 0u8
    response[10] = 0u8
    response[11] = 0u8
    response.toArray()
}

/* Appends one uncompressed presentation-form name. */
@When[test]
private func dnsAppendName(output: ArrayList<Byte>, name: String): Unit {
    for (label in name.split(".")) {
        if (label.isEmpty()) { continue }
        let bytes = label.toArray()
        output.add(UInt8(UInt64(bytes.size)))
        for (value in bytes) { output.add(value) }
    }
    output.add(0u8)
}

/*
 * A response to `request` carrying exactly the supplied answer records. Each
 * record is `(owner, typeCode, ttl, rdata)`; the question is echoed from the
 * request so identity matching succeeds.
 */
@When[test]
private func dnsAnswers(request: Array<Byte>, records: Array<(String, Int64, UInt32, Array<Byte>)>): Array<Byte> {
    let response = ArrayList<Byte>()
    for (value in request) { response.add(value) }
    response[2] = 0x81u8
    response[3] = 0x80u8
    response[6] = UInt8(UInt64((records.size >> 8) & 0xFF))
    response[7] = UInt8(UInt64(records.size & 0xFF))
    response[8] = 0u8
    response[9] = 0u8
    response[10] = 0u8
    response[11] = 0u8
    for ((owner, typeCode, ttl, rdata) in records) {
        dnsAppendName(response, owner)
        response.add(UInt8(UInt64((typeCode >> 8) & 0xFF)))
        response.add(UInt8(UInt64(typeCode & 0xFF)))
        response.add(0u8)
        response.add(1u8)
        response.add(UInt8(UInt64((ttl >> 24) & 0xFFu32)))
        response.add(UInt8(UInt64((ttl >> 16) & 0xFFu32)))
        response.add(UInt8(UInt64((ttl >> 8) & 0xFFu32)))
        response.add(UInt8(UInt64(ttl & 0xFFu32)))
        response.add(UInt8(UInt64((rdata.size >> 8) & 0xFF)))
        response.add(UInt8(UInt64(rdata.size & 0xFF)))
        for (value in rdata) { response.add(value) }
    }
    response.toArray()
}

/* Encodes a target name as CNAME RDATA. */
@When[test]
private func dnsNameRdata(name: String): Array<Byte> {
    let output = ArrayList<Byte>()
    dnsAppendName(output, name)
    output.toArray()
}

/* A negative reply for an alias: the CNAME answer plus an NXDOMAIN SOA
 * authority, which is what gives the failure an RFC 2308 caching duration. */
@When[test]
private func dnsNegativeAlias(request: Array<Byte>, owner: String, target: String): Array<Byte> {
    let response = ArrayList<Byte>()
    for (value in request) { response.add(value) }
    response[2] = 0x81u8
    response[3] = 0x83u8
    response[6] = 0u8
    response[7] = 1u8
    response[8] = 0u8
    response[9] = 1u8
    response[10] = 0u8
    response[11] = 0u8
    dnsAppendName(response, owner)
    for (value in [0u8, 5u8, 0u8, 1u8, 0u8, 0u8, 0u8, 20u8]) { response.add(value) }
    let targetRdata = dnsNameRdata(target)
    response.add(UInt8(UInt64((targetRdata.size >> 8) & 0xFF)))
    response.add(UInt8(UInt64(targetRdata.size & 0xFF)))
    for (value in targetRdata) { response.add(value) }
    /* Authority: one SOA at the zone apex with a five second minimum. */
    dnsAppendName(response, "test")
    for (value in [0u8, 6u8, 0u8, 1u8, 0u8, 0u8, 0u8, 60u8]) { response.add(value) }
    for (value in [0u8, 22u8, 0u8, 0u8]) { response.add(value) }
    for (value in [0u8, 0u8, 0u8, 1u8, 0u8, 0u8, 0u8, 2u8,
        0u8, 0u8, 0u8, 3u8, 0u8, 0u8, 0u8, 4u8, 0u8, 0u8, 0u8, 5u8]) { response.add(value) }
    response.toArray()
}

@When[test]
private func dnsReasonIs(error: DnsError, expected: DnsResolveReason): Bool {
    match ((error.reason, expected)) {
        case (DnsResolveReason.NameNotFound, DnsResolveReason.NameNotFound) => true
        case (DnsResolveReason.NoData, DnsResolveReason.NoData) => true
        case (DnsResolveReason.TemporaryFailure, DnsResolveReason.TemporaryFailure) => true
        case (DnsResolveReason.Cancelled, DnsResolveReason.Cancelled) => true
        case (DnsResolveReason.TimedOut, DnsResolveReason.TimedOut) => true
        case (DnsResolveReason.Closed, DnsResolveReason.Closed) => true
        case (DnsResolveReason.SystemFailure, DnsResolveReason.SystemFailure) => true
        case (DnsResolveReason.InvalidName, DnsResolveReason.InvalidName) => true
        case _ => false
    }
}


@When[test]
@Test
class DnsClientQueryTest {
    @TestCase
    func activeCancellationRetainsNameserverWithoutRetry(): Unit {
        let clock = ManualClock()
        let socket = DnsBlockingDatagram(timeSource: clock)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding([]), timeSource: clock)
        let calls = AtomicInt64(0)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer(), dnsServer(port: 54)], attempts: 2),
            udp: { _ => calls.fetchAdd(1); socket }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        let stop = CancellationSource()
        try {
            let pending = spawnScoped {
                @AssertThrows[DnsError](client.query("active.test", DnsRecordType.A, options: IOOptions(token: stop.token)))
            }
            socket.waitEntered()
            stop.cancel()
            let error = pending.await()
            @Expect(dnsReasonIs(error, DnsResolveReason.Cancelled))
            @Expect(error.nameserver, Some(dnsServer()))
            @Expect(error.localAddress, Some(socket.localAddress))
            @Expect(error.causes.size, 1)
            @Expect(socket.wasReleased())
            @Expect(calls.load(), 1)
            let before = @AssertThrows[DnsError](client.query("new.test", DnsRecordType.A, options: IOOptions(token: stop.token)))
            @Expect(dnsReasonIs(before, DnsResolveReason.Cancelled))
            @Expect(before.nameserver.isNone() && before.localAddress.isNone())
            @Expect(calls.load(), 1)
        } finally { client.close(); engine.shutdown() }
    }

    @TestCase
    func validatedTruncationFallsBackToExactTcpFrame(): Unit { verifyDnsTcpFrame(false) }

    @TestCase
    func tcpResponseCannotRemainTruncated(): Unit { verifyDnsTcpFrame(true) }

    private func verifyDnsTcpFrame(repeatedTc: Bool): Unit {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let wire = dnsEncodeQuery("tc.test", DnsRecordType.A, 0x1234u16)
        let answer = if (repeatedTc) { dnsTruncatedAnswer(wire) } else { dnsAnswer(wire, 42u8) }
        if (repeatedTc) { answer[7] = 0u8 }
        let binding = DnsStreamBinding(dnsFramed(answer))
        let dialer = DnsStreamDialer(engine, binding, timeSource: clock)
        let udp = DnsScriptedDatagram({ q, _ => dnsTruncatedAnswer(q) }, timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
            udp: { _ => udp }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            spawnScoped {
                if (repeatedTc) {
                    let denied = @AssertThrows[DnsError](client.query("tc.test", DnsRecordType.A))
                    @Expect(dnsReasonIs(denied, DnsResolveReason.SystemFailure))
                    @Expect(denied.nameserver, Some(dnsServer()))
                    @Expect(denied.causes.size, 1)
                    @Expect(denied.causes[0] is DnsWireError)
                } else {
                    let accepted = client.query("tc.test", DnsRecordType.A)
                    @Expect(accepted.records[0].data(), [192u8, 0u8, 2u8, 42u8])
                }
            }.await()
            @Expect(binding.written(), dnsFramed(wire))
            @Expect(binding.remaining(), 0)
            @Expect(dialer.connectCount, 1)
            @Expect(udp.isClosed)
        } finally { client.close(); engine.shutdown() }
    }

    @TestCase
    func bindFailureAdvancesToNextServerAndKeepsConfigImmutable(): Unit {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding([]), timeSource: clock)
        let next = dnsServer(port: 54)
        let initial = [dnsServer(), next]
        let config = DnsClientConfig(nameservers: initial, attempts: 1)
        initial[1] = dnsServer()
        config.nameservers[1] = dnsServer(port: 55)
        let calls = AtomicInt64(0)
        let client = DnsClient(config: config, udp: { _ =>
            if (calls.fetchAdd(1) == 0) { throw IOException(IOErrorKind.Other, 0) }
            DnsScriptedDatagram({ q, _ => dnsAnswer(q, 42u8) }, timeSource: clock, peer: next)
        }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let answer = client.query("retry.test", DnsRecordType.A)
            @Expect(answer.records[0].data(), [192u8, 0u8, 2u8, 42u8])
            @Expect(calls.load(), 2)
        } finally { client.close(); engine.shutdown() }
    }

    @TestCase
    func nxdomainNeverEvictsAnotherNameAndNodataExpiresPerFamily(): Unit {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding([]), timeSource: clock)
        let packets = AtomicInt64(0)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
            udp: { _ => DnsScriptedDatagram({ request, _ =>
                packets.fetchAdd(1)
                if (request[13] == b'n') { dnsNegative(request, true) }
                else if (request[request.size - 3] == 28u8) { dnsNegative(request, false) }
                else { dnsAnswer(request, 42u8, ttl: 20u32) }
            }, timeSource: clock) }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let live = client.resolveName("ok.test")
            @Expect(live.addresses.size, 1)
            @Expect(live.nameserver, Some(dnsServer()))
            @Expect(live.expiresAt, Some(clock.now() + 20 * Duration.second))
            let denied = @AssertThrows[DnsError](client.resolveName("no.test"))
            @Expect(dnsReasonIs(denied, DnsResolveReason.NameNotFound))
            @Expect(denied.nameserver, Some(dnsServer()))
            @Expect(@AssertThrows[DnsError](client.resolveName("no.test")).servedFromCache)
            let cached = client.resolveName("ok.test")
            @Expect(cached.servedFromCache && cached.nameserver.isNone())
            @Expect(cached.expiresAt, live.expiresAt)
            @Expect(packets.load(), 3)
            clock.advance(5 * Duration.second)
            let refreshed = client.resolveName("ok.test")
            @Expect(!refreshed.servedFromCache)
            @Expect(refreshed.expiresAt, live.expiresAt)
            @Expect(packets.load(), 4)
        } finally { client.close(); engine.shutdown() }
    }

    @TestCase
    func closeStopsAdmittedReceiveAndReturnsAfterTheSocketIsReleased(): Unit {
        let clock = ManualClock()
        let socket = DnsBlockingDatagram(timeSource: clock)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding([]), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 2),
            udp: { _ => socket }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let pending = spawnScoped { @AssertThrows[DnsError](client.query("stop.test", DnsRecordType.A)) }
            socket.waitEntered()
            client.close()
            @Expect(socket.wasReleased())
            let error = pending.await()
            @Expect(dnsReasonIs(error, DnsResolveReason.Cancelled))
            @Expect(error.nameserver, Some(dnsServer()))
            @Expect(dialer.connectCount, 0)
        } finally { client.close(); engine.shutdown() }
    }

    /*
     * Upstream `publicQueryAndLookupUseRealUdpAndRetainAbsoluteCacheExpiry`: one
     * validated answer is parsed and its absolute expiry is retained.
     */
    @TestCase
    func validatedAnswerIsParsedAndRetainedUntilItsAbsoluteExpiry(): Unit {
        let clock = ManualClock()
        let socket2 = DnsScriptedDatagram({ query, _ => dnsAnswer(query, 7u8) }, timeSource: clock)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let binding = DnsStreamBinding(Array<Byte>())
        let dialer = DnsStreamDialer(engine, binding, timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()],
            queryTimeout: Duration.second, attempts: 1), udp: { _ => socket2 }, tcp: dialer,
            ids: DnsFixedIds(), clock: clock)
        try {
            let answer = client.query("cache.test", DnsRecordType.A)
            @Expect(answer.records.size, 1)
            @Expect(answer.records[0].data(), [192u8, 0u8, 2u8, 7u8])
            @Expect(answer.records[0].ttl, 30u32)
            @Expect(answer.responseCode, 0)
            @Expect(socket2.sentCount, 1)
            @Expect(dialer.connectCount, 0)
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    /* A literal bypasses every query and every cache. */
    @TestCase
    func numericHostBypassesTheWireEntirely(): Unit {
        let clock = ManualClock()
        let built = AtomicInt64(0)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()]),
            udp: { _ => built.fetchAdd(1); DnsBlockingDatagram(timeSource: clock) }, tcp: dialer,
            ids: DnsFixedIds(), clock: clock)
        try {
            let endpoints = client.resolve("127.0.0.9", 8080, options: IOOptions())
            @Expect(endpoints.size, 1)
            @Expect(endpoints[0], IPSocketAddress("127.0.0.9", 8080))
            @Expect(built.load(), 0)
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    /*
     * Upstream `wrongSourceIdAndQuestionAreIgnoredBeforeValidUdpResponse`:
     * a wrong source, a wrong transaction id and a wrong question are all
     * ignored, and the valid answer that follows is still accepted.
     */
    @TestCase
    func wrongSourceIdAndQuestionAreIgnoredBeforeAValidAnswer(): Unit {
        let clock = ManualClock()
        let socket = DnsScriptedDatagram({ query, index =>
            let valid = dnsAnswer(query, 17u8)
            match (index) {
                case 0 => dnsAnswer(query, 7u8)
                case 1 =>
                    let wrongId = valid.clone()
                    wrongId[1] = wrongId[1] ^ 1u8
                    wrongId
                case 2 =>
                    let wrongQuestion = valid.clone()
                    /* The question's QTYPE is the last four bytes of the query. */
                    let qtype = query.size - 4
                    wrongQuestion[qtype] = 0u8
                    wrongQuestion[qtype + 1] = 28u8
                    wrongQuestion
                case _ => valid
            }
        }, timeSource: clock, sourceOf: { index =>
            if (index == 0) { IPSocketAddress("192.0.2.99", 53) } else { dnsServer() }
        })
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
            udp: { _ => socket }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let answer = client.query("identity.test", DnsRecordType.A)
            @Expect(answer.records[0].data(), [192u8, 0u8, 2u8, 17u8])
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    /*
     * A datagram from another source is not the chosen server's answer: the
     * client keeps reading and reports a temporary failure once its bounded
     * packet allowance is gone.
     */
    @TestCase
    func foreignSourceTrafficNeverProducesAnAnswer(): Unit {
        let clock = ManualClock()
        let rogue = IPSocketAddress("192.0.2.99", 53)
        let socket = DnsScriptedDatagram({ query, _ => dnsAnswer(query, 5u8) },
            timeSource: clock, peer: rogue)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
            udp: { _ => socket }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let error = try {
                let _ = client.query("foreign.test", DnsRecordType.A)
                throw IllegalStateException("A foreign-source answer was accepted")
            } catch (value: DnsError) {
                value
            }
            @Expect(dnsReasonIs(error, DnsResolveReason.TemporaryFailure))
            @Expect(socket.sentCount, 1)
            @Expect(dialer.connectCount, 0)
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    /* An empty nameserver list refuses a query and never builds a datagram. */
    @TestCase
    func emptyNameserversRefuseAQueryWithoutATransport(): Unit {
        let clock = ManualClock()
        let built = AtomicInt64(0)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(),
            udp: { _ => built.fetchAdd(1); DnsBlockingDatagram(timeSource: clock) }, tcp: dialer,
            ids: DnsFixedIds(), clock: clock)
        try {
            let error = try {
                let _ = client.query("nowhere.test", DnsRecordType.A)
                throw IllegalStateException("An empty nameserver list produced a query")
            } catch (value: DnsError) {
                value
            }
            @Expect(dnsReasonIs(error, DnsResolveReason.SystemFailure))
            @Expect(built.load(), 0)
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    /*
     * Upstream `malformedMatchingResponseAndUnrelatedSectionsCannotPoisonCache`,
     * three public lookups on one client, each on a fresh datagram exchange.
     * Exchange 1 delivers exactly one matching packet whose full decode fails:
     * the header and question match this transaction, but the body declares an
     * answer it does not carry. That attempt must end on the attributable
     * failure rather than keep reading, so the fixture sends one packet only and
     * refuses a second receive; a client that continued would observe a
     * timeout instead and fail the reason assertion. Exchange 2 puts an
     * unrelated owner in the answer section and the queried owner in the
     * additional section, so the answer section holds nothing for the query and
     * the lookup is NoData rather than an address. Exchange 3 is a fresh valid
     * answer that must succeed, proving the crossed sections left no negative
     * cache entry behind.
     */
    @TestCase
    func malformedMatchingMessageAndCrossedSectionsDoNotPoisonTheNextLookup(): Unit {
        let clock = ManualClock()
        let opened = AtomicInt64(0)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
            udp: { _ =>
                match (opened.fetchAdd(1)) {
                    /*
                     * A and AAAA attempts of the malformed lookup: one packet
                     * each. A second receive within the same attempt is a
                     * failure, so a client that does not terminate on the
                     * decode error sees a timeout instead of this verdict.
                     */
                    case 0 | 1 => DnsScriptedDatagram({ request, index =>
                        if (index > 0) { throw IOException(IOErrorKind.TimedOut, 0) }
                        dnsDeclaredAnswerOnly(request)
                    }, timeSource: clock)
                    /* A and AAAA attempts for the crossed-sections lookup. */
                    case 2 | 3 => DnsScriptedDatagram({ request, _ =>
                        dnsCrossedSections(request, "poison.test", "evil.test", 77u8)
                    }, timeSource: clock)
                    /* A answers; AAAA has no address for this name. */
                    case 4 => DnsScriptedDatagram({ request, _ => dnsAnswer(request, 33u8) }, timeSource: clock)
                    case 5 => DnsScriptedDatagram({ request, _ => dnsEmptyAnswer(request) }, timeSource: clock)
                    case _ => throw IllegalStateException("the poisoned lookups opened an extra socket")
                }
            }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let malformed = @AssertThrows[DnsError](client.resolveName("poison.test"))
            @Expect(dnsReasonIs(malformed, DnsResolveReason.SystemFailure))
            @Expect(malformed.nameserver, Some(dnsServer()))
            /*
             * The exact codec exception for the datagram that was rejected is
             * retained, so the failure is attributable to the selected peer's
             * own bytes rather than being a causeless classification.
             */
            @Expect(malformed.causes.size, 1)
            if (let Some(wire) <- (malformed.causes[0] as DnsWireError)) {
                match (wire.problem) {
                    case DnsWireProblem.Malformed => ()
                    case _ => throw IllegalStateException("the retained DNS wire cause is not Malformed")
                }
            } else {
                throw IllegalStateException("the malformed datagram lost its DNS wire cause")
            }

            let noData = @AssertThrows[DnsError](client.resolveName("poison.test"))
            @Expect(dnsReasonIs(noData, DnsResolveReason.NoData))
            @Expect(noData.nameserver, Some(dnsServer()))

            let valid = client.resolveName("poison.test")
            @Expect(valid.addresses.size, 1)
            @Expect(valid.addresses[0].toString(), "192.0.2.33")
            @Expect(valid.canonicalHost, "poison.test")
            @Expect(valid.nameserver, Some(dnsServer()))
            @Expect(!valid.servedFromCache)
            @Expect(opened.load(), 6)
            @Expect(dialer.connectCount, 0)
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    /*
     * The envelope (header and question) is untrustworthy for this transaction:
     * it cannot even be decoded, so it never establishes a positive match. Such
     * a packet stays in the ignored class — the attempt keeps reading and a
     * later valid answer from the selected peer still wins. Terminal
     * attribution is reserved for a packet that matched and then failed to
     * decode, so a spoofable header-only datagram cannot end the attempt.
     */
    @TestCase
    func undecodableEnvelopeBeforeAnyMatchIsIgnored(): Unit {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let socket = DnsScriptedDatagram({ request, index =>
            match (index) {
                /* Matching transaction bytes, but the question section is cut. */
                case 0 => request.slice(0, 14)
                case _ => dnsAnswer(request, 44u8)
            }
        }, timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
            udp: { _ => socket }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let answer = client.query("envelope.test", DnsRecordType.A)
            @Expect(answer.records.size, 1)
            @Expect(answer.records[0].data(), [192u8, 0u8, 2u8, 44u8])
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    /*
     * The other side of the same branch: a matching datagram larger than the
     * configured message bound is discarded before any parser runs, so it is
     * still an attributable SystemFailure with the selected peer, but it has no
     * codec exception to retain. The two must not be conflated.
     */
    @TestCase
    func oversizedMatchingDatagramHasNoWireCause(): Unit {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let socket = DnsScriptedDatagram({ request, _ =>
            let oversized = ArrayList<Byte>()
            for (value in request) { oversized.add(value) }
            oversized[2] = 0x81u8
            oversized[3] = 0x80u8
            for (_ in 0..512) { oversized.add(0u8) }
            oversized.toArray()
        }, timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1,
            maximumMessageBytes: 512), udp: { _ => socket }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let error = @AssertThrows[DnsError](client.query("oversized.test", DnsRecordType.A))
            @Expect(dnsReasonIs(error, DnsResolveReason.SystemFailure))
            @Expect(error.nameserver, Some(dnsServer()))
            @Expect(error.causes.size, 0)
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    /*
     * Only the explicitly injected fallback answers an empty nameserver list. */
    @TestCase
    func explicitFallbackIsUsedForNamesAndRecorded(): Unit {
        let clock = ManualClock()
        let fallback = DnsFallbackResolver(timeSource: clock)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let used = AtomicInt64(0)
        let client = DnsClient(config: DnsClientConfig(),
            udp: { _ => used.fetchAdd(1); DnsBlockingDatagram(timeSource: clock) }, tcp: dialer,
            ids: DnsFixedIds(), clock: clock, fallback: Some(fallback))
        try {
            let endpoints = client.resolve("fallback.test", 443, options: IOOptions())
            @Expect(endpoints.size, 1)
            @Expect(endpoints[0], IPSocketAddress("198.51.100.9", 443))
            @Expect(fallback.calls.load(), 1)
            @Expect(used.load(), 0)
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    /*
     * Upstream `dnsTransportFailuresRetainSelectedNameserver` timeout class and
     * `cancelledExpiredAndClosedCallsRetainPublicResolveClassifications`, at the
     * Oros public `DnsClient.resolveName` entry: a caller stop that has already
     * settled is classified before a nameserver is chosen, so no peer is
     * attributed and no datagram socket exists. Assertions compare against the
     * supplied deadline itself, not merely the presence of a witness.
     */
    @TestCase
    func expiredDeadlineIsATimeoutWithNoPeerAndNoSocket(): Unit {
        let clock = ManualClock()
        let opened = AtomicInt64(0)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()]),
            udp: { _ => opened.fetchAdd(1); DnsBlockingDatagram(timeSource: clock) }, tcp: dialer,
            ids: DnsFixedIds(), clock: clock)
        try {
            let supplied = clock.now()
            let options = IOOptions(deadline: Some(supplied))
            let error = @AssertThrows[DnsError](client.resolveName("deadline.test", options: options))
            @Expect(dnsReasonIs(error, DnsResolveReason.TimedOut))
            @Expect(error.kind, IOErrorKind.TimedOut)
            @Expect(error.nameserver.isNone())
            @Expect(error.expiredDeadline.isSome())
            if (let Some(witnessed) <- error.expiredDeadline) {
                @Expect(witnessed == supplied)
            }
            @Expect(!error.servedFromCache)
            @Expect(error.causes.size, 1)
            @Expect(opened.load(), 0)
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    @TestCase
    func cancelledCallIsCancelledWithNoPeerAndNoSocket(): Unit {
        let clock = ManualClock()
        let opened = AtomicInt64(0)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()]),
            udp: { _ => opened.fetchAdd(1); DnsBlockingDatagram(timeSource: clock) }, tcp: dialer,
            ids: DnsFixedIds(), clock: clock)
        let stop = CancellationSource()
        stop.cancel()
        try {
            let options = IOOptions(token: stop.token)
            let error = @AssertThrows[DnsError](client.resolveName("cancel.test", options: options))
            @Expect(dnsReasonIs(error, DnsResolveReason.Cancelled))
            @Expect(error.kind, IOErrorKind.Cancelled)
            @Expect(error.nameserver.isNone())
            @Expect(error.expiredDeadline.isNone())
            @Expect(opened.load(), 0)
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    @TestCase
    func closedClientKeepsTheClosedClassForNamesAndLiterals(): Unit {
        let clock = ManualClock()
        let opened = AtomicInt64(0)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()]),
            udp: { _ => opened.fetchAdd(1); DnsBlockingDatagram(timeSource: clock) }, tcp: dialer,
            ids: DnsFixedIds(), clock: clock)
        client.close()
        @Expect(client.isClosed())
        let named = @AssertThrows[DnsError](client.resolveName("closed.test"))
        @Expect(dnsReasonIs(named, DnsResolveReason.Closed))
        @Expect(named.kind, IOErrorKind.Closed)
        @Expect(named.nameserver.isNone())
        let literal = @AssertThrows[DnsError](client.resolveName("192.0.2.7"))
        @Expect(dnsReasonIs(literal, DnsResolveReason.Closed))
        @Expect(opened.load(), 0)
        engine.shutdown()
    }
}


/*
 * Upstream `cnameTraversalUsesAnswerOwnersAndRejectsConflictingTargets`: the
 * CNAME owner is the queried name, the answer lives under that target, and two
 * different targets for one owner are a `SystemFailure` attributed to the
 * nameserver that answered. Each query builds its own datagram endpoint, as the
 * client owns and closes one socket per exchange.
 */
@When[test]
@Test
class DnsCnameOwnerConflictTest {
    @TestCase
    func answerOwnerSelectsCanonicalHostAndConflictIsAttributed(): Unit {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
            udp: { _ =>
                DnsScriptedDatagram({ request, _ =>
                    let typeCode = Int64(request[request.size - 4]) * 256 + Int64(request[request.size - 3])
                    let queried = if (request[13] == b'a') { "alias.test" } else { "conflict.test" }
                    if (typeCode == 1 && queried == "alias.test") {
                        dnsAnswers(request, [
                            (queried, 5i64, 20u32, dnsNameRdata("target.test")),
                            ("target.test", 1i64, 10u32, [192u8, 0u8, 2u8, 61u8])
                        ])
                    } else if (typeCode == 1) {
                        dnsAnswers(request, [
                            (queried, 5i64, 20u32, dnsNameRdata("first.test")),
                            (queried, 5i64, 20u32, dnsNameRdata("second.test"))
                        ])
                    } else {
                        dnsEmptyAnswer(request)
                    }
                }, timeSource: clock)
            }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let result = client.resolveName("alias.test")
            @Expect(result.canonicalHost, "target.test")
            @Expect(result.addresses.size, 1)
            @Expect(result.addresses[0].toString(), "192.0.2.61")
            @Expect(result.nameserver, Some(dnsServer()))

            let conflict = @AssertThrows[DnsError](client.resolveName("conflict.test"))
            @Expect(dnsReasonIs(conflict, DnsResolveReason.SystemFailure))
            @Expect(conflict.nameserver, Some(dnsServer()))
        } finally {
            client.close()
            engine.shutdown()
        }
    }

    /* CNAME plus address for one owner is contradictory, not an address answer. */
    @TestCase
    func aliasAndAddressForOneOwnerAreContradictory(): Unit {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
            udp: { _ =>
                DnsScriptedDatagram({ request, _ =>
                    let typeCode = Int64(request[request.size - 4]) * 256 + Int64(request[request.size - 3])
                    if (typeCode == 1) {
                        dnsAnswers(request, [
                            ("alias.test", 5i64, 20u32, dnsNameRdata("target.test")),
                            ("alias.test", 1i64, 10u32, [192u8, 0u8, 2u8, 62u8])
                        ])
                    } else {
                        dnsEmptyAnswer(request)
                    }
                }, timeSource: clock)
            }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let error = @AssertThrows[DnsError](client.resolveName("alias.test"))
            @Expect(dnsReasonIs(error, DnsResolveReason.SystemFailure))
            @Expect(error.nameserver, Some(dnsServer()))
        } finally {
            client.close()
            engine.shutdown()
        }
    }
}

/*
 * Upstream `fullResultCapacityDoesNotQueryAnotherFamily`, mapped to the Oros
 * bound: `DnsLookupResult` holds at most 16 addresses for one lookup. Sixteen
 * distinct A records fill it, so the AAAA exchange is never made. A name with
 * fewer records is the contrast case and does query the second family, which
 * keeps the assertion discriminating rather than tautological.
 */
@When[test]
@Test
class DnsResultCapacityTest {
    private func aRecords(count: Int64): Array<(String, Int64, UInt32, Array<Byte>)> {
        let records = ArrayList<(String, Int64, UInt32, Array<Byte>)>()
        for (index in 0..count) {
            records.add(("capacity.test", 1i64, 30u32, [192u8, 0u8, 2u8, UInt8(UInt64(index + 1))]))
        }
        records.toArray()
    }

    @TestCase
    func sixteenAddressesSkipTheSecondFamilyWhileFewerDoNot(): Unit {
        for ((count, expectedPackets) in [(16i64, 1i64), (1i64, 2i64)]) {
            let clock = ManualClock()
            let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
            let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
            let packets = AtomicInt64(0)
            let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
                udp: { _ =>
                    DnsScriptedDatagram({ request, _ =>
                        packets.fetchAdd(1)
                        let typeCode = Int64(request[request.size - 4]) * 256 + Int64(request[request.size - 3])
                        if (typeCode == 1) { dnsAnswers(request, aRecords(count)) } else { dnsEmptyAnswer(request) }
                    }, timeSource: clock)
                }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
            try {
                let result = client.resolveName("capacity.test")
                @Expect(result.addresses.size, count)
                @Expect(result.addresses[count - 1].toString(),
                    "192.0.2.${count}")
                @Expect(packets.load(), expectedPackets)
            } finally {
                client.close()
                engine.shutdown()
            }
        }
    }
}

/*
 * Upstream `rfc2308CacheRetainsNxdomainVersusNodataWithoutNewPackets`: after one
 * pass answering NXDOMAIN, NODATA and an alias-to-NXDOMAIN, a second pass over
 * the same three names is answered from the negative cache with no new packet
 * and no attributed peer, while each name keeps its own verdict.
 */
@When[test]
@Test
class DnsNegativeCacheVerdictTest {
    @TestCase
    func nxdomainAndNodataKeepSeparateVerdictsWithoutNewPackets(): Unit {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let packets = AtomicInt64(0)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
            udp: { _ =>
                DnsScriptedDatagram({ request, _ =>
                    packets.fetchAdd(1)
                    let typeCode = Int64(request[request.size - 4]) * 256 + Int64(request[request.size - 3])
                    let firstLabel = request[13]
                    if (firstLabel == b'e') {
                        /* empty.test exists but holds no address record of either family. */
                        dnsNegative(request, false)
                    } else if (firstLabel == b'a' && typeCode == 1) {
                        /* alias.test is a CNAME to a name that does not exist. */
                        dnsNegativeAlias(request, "alias.test", "missing.test")
                    } else {
                        /* missing.test, and every AAAA attempt, does not exist. */
                        dnsNegative(request, true)
                    }
                }, timeSource: clock)
            }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            for (pass in 0..2) {
                let missing = @AssertThrows[DnsError](client.resolveName("missing.test"))
                @Expect(dnsReasonIs(missing, DnsResolveReason.NameNotFound))
                let empty = @AssertThrows[DnsError](client.resolveName("empty.test"))
                @Expect(dnsReasonIs(empty, DnsResolveReason.NoData))
                let alias = @AssertThrows[DnsError](client.resolveName("alias.test"))
                @Expect(dnsReasonIs(alias, DnsResolveReason.NameNotFound))
                if (pass == 0) {
                    @Expect(missing.nameserver, Some(dnsServer()))
                    @Expect(empty.nameserver, Some(dnsServer()))
                    @Expect(alias.nameserver, Some(dnsServer()))
                } else {
                    @Expect(missing.servedFromCache && missing.nameserver.isNone())
                    @Expect(empty.servedFromCache && empty.nameserver.isNone())
                    @Expect(alias.servedFromCache && alias.nameserver.isNone())
                }
            }
            /*
             * Pass one: missing.test is name-wide NXDOMAIN, so its AAAA attempt
             * hits the cache and costs one packet; empty.test costs A and AAAA;
             * alias.test costs one A exchange before its NXDOMAIN verdict
             * caches. Pass two must add nothing at all.
             */
            @Expect(packets.load(), 4)
        } finally {
            client.close()
            engine.shutdown()
        }
    }
}

/*
 * Upstream `zeroTtlNeverCreatesAPositiveCacheEntry`: two lookups of the same
 * name each reach the wire and each see the fresh answer, because a zero-TTL
 * answer is returned but never retained.
 */
@When[test]
@Test
class DnsZeroTtlTest {
    @TestCase
    func zeroTtlAnswerIsReturnedButNeverCached(): Unit {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let packets = AtomicInt64(0)
        let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
            udp: { _ =>
                DnsScriptedDatagram({ request, _ =>
                    packets.fetchAdd(1)
                    let typeCode = Int64(request[request.size - 4]) * 256 + Int64(request[request.size - 3])
                    if (typeCode == 1) {
                        dnsAnswer(request, UInt8(UInt64(packets.load())), ttl: 0u32)
                    } else {
                        dnsEmptyAnswer(request)
                    }
                }, timeSource: clock)
            }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let first = client.resolveName("zero.test")
            @Expect(first.addresses.size, 1)
            @Expect(first.addresses[0].toString(), "192.0.2.1")
            @Expect(!first.servedFromCache)
            let firstExpiry = first.expiresAt
            let second = client.resolveName("zero.test")
            @Expect(second.addresses.size, 1)
            @Expect(second.addresses[0].toString(), "192.0.2.3")
            @Expect(!second.servedFromCache)
            @Expect(second.nameserver, Some(dnsServer()))
            @Expect(packets.load(), 4)
            /* A zero TTL is still reported as an absolute expiry, never cached. */
            @Expect(firstExpiry, Some(clock.now()))
        } finally {
            client.close()
            engine.shutdown()
        }
    }
}


/*
 * A nameserver that accepts the query and lets this attempt's own deadline
 * expire. Advancing the caller's clock past the attempt share and rechecking
 * the options produces the tracked expiry the client attributes to this
 * attempt, which is what a real silent server looks like from here.
 */
@When[test]
private class DnsSilentDatagram <: DatagramSocket {
    private let time: ManualClock
    private let advance: Duration
    var sends = 0
    var closes = 0

    init(time: ManualClock, advance!: Duration) {
        this.time = time
        this.advance = advance
    }

    public prop clock: Clock { get() { time } }
    public prop localAddress: IPSocketAddress { get() { IPSocketAddress("127.0.0.1", 40002) } }
    public func sendTo(destination: IPSocketAddress, source: ByteView, options!: IOOptions): Unit {
        options.checkActive(time)
        sends++
    }
    public func receiveFrom(_: Array<Byte>, options!: IOOptions): Datagram {
        options.checkActive(time)
        time.advance(advance)
        options.checkActive(time)
        throw IllegalStateException("the attempt deadline did not expire")
    }
    public func close(): Unit { closes++ }
}

/*
 * Upstream `silentDnsAttemptsLeaveBudgetForServerAndPassFailover`: one attempt's
 * own share expiring must not end the logical lookup, so the next configured
 * server (or the next pass over the same server) still gets its own budget and
 * its answer is returned before the shorter caller deadline.
 */
@When[test]
@Test
func silentAttemptPassesFailoverToTheNextServer(): Unit {
    for (retrySameServer in [false, true]) {
        let clock = ManualClock()
        let first = IPSocketAddress("192.0.2.53", 53)
        let second = IPSocketAddress("192.0.2.54", 53)
        let nameservers = if (retrySameServer) { [first] } else { [first, second] }
        let answering = if (retrySameServer) { first } else { second }
        let opened = AtomicInt64(0)
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let client = DnsClient(config: DnsClientConfig(nameservers: nameservers,
            attempts: if (retrySameServer) { 2 } else { 1 }, queryTimeout: Duration.second),
            udp: { _ =>
                if (opened.fetchAdd(1) == 0) { DnsSilentDatagram(clock, advance: 300 * Duration.millisecond) }
                else { DnsScriptedDatagram({ request, _ => dnsAnswer(request, 88u8) }, timeSource: clock, peer: answering) }
            }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let until = clock.now() + 500 * Duration.millisecond
            let answer = client.query("failover.test", DnsRecordType.A, options: IOOptions(deadline: Some(until)))
            @Expect(clock.now() < until)
            @Expect(answer.records.size, 1)
            @Expect(answer.records[0].data(), [192u8, 0u8, 2u8, 88u8])
            @Expect(opened.load(), 2)
        } finally { client.close(); engine.shutdown() }
    }
}

/*
 * Upstream `exhaustedResponseCodesRetainTheLastRespondingNameserver` and
 * `unsupportedResponseCodeRetainsRespondingNameserver`: SERVFAIL is transient,
 * so the next configured server is tried and the last server that actually
 * answered is retained; another non-zero RCODE is attributed to the one server
 * that produced it.
 */
@When[test]
private func dnsRcode(request: Array<Byte>, low: Byte): Array<Byte> {
    let response = ArrayList<Byte>()
    for (value in request) { response.add(value) }
    response[2] = 0x81u8
    response[3] = low
    response[6] = 0u8
    response[7] = 0u8
    response[8] = 0u8
    response[9] = 0u8
    response[10] = 0u8
    response[11] = 0u8
    response.toArray()
}

@When[test]
@Test
func temporaryResponseCodesRetainTheLastRespondingServer(): Unit {
    let clock = ManualClock()
    let first = IPSocketAddress("192.0.2.53", 53)
    let second = IPSocketAddress("192.0.2.54", 53)
    let packets = AtomicInt64(0)
    let sockets = AtomicInt64(0)
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
    let client = DnsClient(config: DnsClientConfig(nameservers: [first, second], attempts: 1),
        udp: { _ =>
            /* One socket per attempt: the client owns and closes each exchange.
             * The ordinal is the configured server order, so the answer's source
             * matches the server this attempt selected. */
            let server = if (sockets.fetchAdd(1) == 0) { first } else { second }
            DnsScriptedDatagram({ request, _ =>
                packets.fetchAdd(1)
                dnsRcode(request, if (server == first) { 0x82u8 } else { 0x85u8 })
            }, timeSource: clock, peer: server)
        }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
    try {
        let error = @AssertThrows[DnsError](client.query("servfail.test", DnsRecordType.A))
        @Expect(dnsReasonIs(error, DnsResolveReason.TemporaryFailure))
        @Expect(error.nameserver, Some(second))
        @Expect(packets.load(), 2)
    } finally { client.close(); engine.shutdown() }
}

@When[test]
@Test
func unsupportedResponseCodeIsAttributedToItsServer(): Unit {
    let clock = ManualClock()
    let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
    let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
    let client = DnsClient(config: DnsClientConfig(nameservers: [dnsServer()], attempts: 1),
        udp: { _ => DnsScriptedDatagram({ request, _ => dnsRcode(request, 0x81u8) }, timeSource: clock) },
        tcp: dialer, ids: DnsFixedIds(), clock: clock)
    try {
        let error = @AssertThrows[DnsError](client.resolveName("formerr.test"))
        @Expect(dnsReasonIs(error, DnsResolveReason.SystemFailure))
        @Expect(error.nameserver, Some(dnsServer()))
    } finally { client.close(); engine.shutdown() }
}

/*
 * Nameserver identity is a numeric endpoint. Upstream
 * `directConfigRejectsUnsupportedNameserverZonesBeforeQueries`,
 * `numericNameserverZonesUseCanonicalEndpointIdentity` and
 * `equivalentNameserverScopesDoNotConsumeTheServerLimit` (Wirestack
 * src/net/dns_resolver_test.cj): a numeric scope of zero is the same endpoint as
 * no scope, the configured list is owned, and the eight-server bound holds.
 */
@When[test]
@Test
func nameserverZonesAreCanonicalAndOwned(): Unit {
    let octets = Array<Byte>(16, repeat: 0u8)
    octets[0] = 0xFEu8
    octets[1] = 0x80u8
    octets[15] = 1u8
    let plain: IPAddress = IPv6Address.readBigEndian(octets)
    let scopedOne: IPAddress = IPv6Address(octets, scopeId: Some(1u32))
    let scopedZero: IPAddress = IPv6Address(octets, scopeId: Some(0u32))
    @Expect(plain != scopedZero && plain != scopedOne)
    let canonical = IPSocketAddress(plain, 53)
    @Expect(IPSocketAddress(scopedZero, 53) != canonical)

    let config = DnsClientConfig(nameservers: [IPSocketAddress(scopedZero, 53), canonical,
        IPSocketAddress(scopedOne, 53)])
    let retained = config.nameservers
    @Assert(retained.size, 3)
    @Expect(retained[0], canonical)
    @Expect(retained[1], canonical)
    @Expect(retained[2], IPSocketAddress(scopedOne, 53))

    let input = [IPSocketAddress(scopedOne, 53)]
    let owned = DnsClientConfig(nameservers: input)
    input[0] = canonical
    @Expect(owned.nameservers[0], IPSocketAddress(scopedOne, 53))
    let handedOut = owned.nameservers
    handedOut[0] = canonical
    @Expect(owned.nameservers[0], IPSocketAddress(scopedOne, 53))

    @AssertThrows[IllegalArgumentException](DnsClientConfig(nameservers: Array<IPSocketAddress>(9, { _ => canonical })))
    @AssertThrows[IllegalArgumentException](DnsClientConfig(nameservers: [IPSocketAddress(plain, 0)]))
}

@When[test]
@Test
func dnsReplyMatchesCanonicalScopeButNotAnotherPortOrInterface(): Unit {
    let bytes = Array<Byte>(16, repeat: 0u8)
    bytes[0] = 0xfeu8
    bytes[1] = 0x80u8
    bytes[15] = 1u8
    let plain = IPSocketAddress(IPv6Address.readBigEndian(bytes), 53)
    let zero = IPSocketAddress(IPv6Address(bytes, scopeId: Some(0u32)), 53)
    let other = IPSocketAddress(IPv6Address(bytes, scopeId: Some(2u32)), 53)
    let wrongPort = IPSocketAddress(plain.address, 54)
    for ((configured, source) in [(plain, zero), (zero, plain), (zero, zero), (other, other)]) {
        let clock = ManualClock()
        let engine = ProviderEngine(EngineLimits(16384, 4, 4), clock)
        let dialer = DnsStreamDialer(engine, DnsStreamBinding(Array<Byte>()), timeSource: clock)
        let wrongZone = if (configured == other) { zero } else { other }
        let client = DnsClient(config: DnsClientConfig(nameservers: [configured], attempts: 1),
            udp: { _ => DnsScriptedDatagram({ request, index => dnsAnswer(request, UInt8(index + 1)) },
                timeSource: clock, sourceOf: { index =>
                    if (index == 0) { wrongZone } else if (index == 1) { wrongPort } else { source }
                }) }, tcp: dialer, ids: DnsFixedIds(), clock: clock)
        try {
            let answer = client.query("scope.test", DnsRecordType.A)
            @Assert(answer.records.size, 1)
            @Expect(answer.records[0].data(), [192u8, 0u8, 2u8, 3u8])
        } finally { client.close(); engine.shutdown() }
    }
}
