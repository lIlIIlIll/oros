package oros.net

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.sync.AtomicInt64
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class DnsDeadlinePeer <: DatagramSocket & TcpDialer & DnsTransactionIds {
    private let time: ManualClock
    private let delay: Duration
    private let expire: Bool
    private let cleanupDelay: Duration
    let failure = IOException(IOErrorKind.TimedOut, 0, nativeStatus: 110)
    var settled: ?IOException = None
    let nameserver = IPSocketAddress("192.0.2.53", 53)
    var exhaustedQueries = 0
    var closes = 0

    init(time: ManualClock, delay: Duration, expire!: Bool, cleanupDelay!: Duration = 6 * Duration.second) {
        this.time = time
        this.delay = delay
        this.expire = expire
        this.cleanupDelay = cleanupDelay
    }
    public prop clock: Clock { get() { time } }
    public prop localAddress: IPSocketAddress { get() { IPSocketAddress("127.0.0.1", 40000) } }
    public func next(): UInt16 { 7u16 }
    public func connect(_: IPSocketAddress, options!: IOOptions): TcpConnection {
        throw IllegalStateException("a timed out UDP query cannot initiate TCP fallback")
    }
    public func sendTo(destination: IPSocketAddress, source: ByteView, options!: IOOptions): Unit {
        options.checkActive(time)
        if (destination != nameserver || source.size <= 12) { throw IllegalStateException("unexpected DNS question") }
    }
    public func receiveFrom(_: Array<Byte>, options!: IOOptions): Datagram {
        options.checkActive(time)
        exhaustedQueries++
        time.advance(delay)
        if (expire) {
            try { options.checkActive(time) }
            catch (error: IOException) { settled = Some(error); throw error }
            throw IllegalStateException("scripted deadline did not expire")
        }
        settled = Some(failure)
        throw failure
    }
    public func close(): Unit {
        closes++
        // The observer runs after the socket closes. Expiry during cleanup
        // must not replace the already settled native timeout or DNS cap.
        time.advance(cleanupDelay)
    }
}

@When[test]
@Test
func dnsEventUsesTheActuallyExpiredCapNotTheClockAtDelivery(): Unit {
    for ((query, parent, delay, expected) in [(1, 4, 1, 1), (4, 1, 1, 2), (1, 1, 1, 2), (1, 4, 1, 0), (1, 4, 0, 0)]) {
        let time = ManualClock()
        let peer = DnsDeadlinePeer(time, delay * Duration.second, expire: expected != 0)
        let settings = DnsClientConfig(nameservers: [peer.nameserver], attempts: 1, queryTimeout: query * Duration.second)
        let resolver = DnsClient(config: settings, udp: { _ => peer }, tcp: peer, ids: peer, clock: time)
        let options = IOOptions(deadline: Some(time.now() + parent * Duration.second))
        let events = NetworkEventBuffer()
        try {
            let err = @AssertThrows[DnsError](resolveEndpoints("time.example.test.", 80, Some<Resolver>(resolver),
                NetworkTimeoutPolicy(), options: options, observer: Some(NetworkObserver(events))))
            @Expect(err.kind == IOErrorKind.TimedOut && err.transferred == 0 && err.nameserver == Some(peer.nameserver))
            @Expect(refEq(err.causes[0], peer.settled.getOrThrow()) && peer.exhaustedQueries == 1 && peer.closes == 1)
            let batch = events.drain()
            @Assert(batch.size, 2)
            let end = batch[1]
            @Expect(batch[0].attemptId.isSome() && end.attemptId == batch[0].attemptId)
            @Expect(match ((end.kind, end.outcome, end.stage, end.errorCode)) {
                case (DnsCompleted, Failed, Some(Dns), Some(TimedOut)) => true
                case _ => false
            })
            @Expect(match ((end.timeoutReason, end.timeoutStage)) {
                case (Some(StageLimit), Some(Dns)) => expected == 1
                case (Some(TotalDeadline), None) => expected == 2
                case (None, None) => expected == 0
                case _ => false
            })
        } finally { resolver.close() }
    }
}

@When[test]
@Test
func dnsRetriesOnlyWhenTheActualAttemptDeadlineWins(): Unit {
    for (deadlineWon in [false, true]) {
        let time = ManualClock()
        let peer = DnsDeadlinePeer(time, Duration.second, expire: deadlineWon, cleanupDelay: Duration.Zero)
        let second = IPSocketAddress("192.0.2.54", 53)
        let config = DnsClientConfig(nameservers: [peer.nameserver, second], attempts: 1, queryTimeout: 2 * Duration.second)
        let secondFailure = IOException(IOErrorKind.Closed, 0)
        let opened = AtomicInt64(0)
        let resolver = DnsClient(config: config, udp: { _ =>
            if (opened.fetchAdd(1) == 1) { throw secondFailure }
            peer
        }, tcp: peer, ids: peer, clock: time)
        try {
            let result = @AssertThrows[DnsError](resolver.query("time.example.test.", DnsRecordType.A))
            if (deadlineWon) {
                @Expect(opened.load() == 2 && refEq(result.causes[0], secondFailure) && result.nameserver == Some(second))
            } else {
                @Expect(opened.load() == 1 && result.expiredDeadline.isNone() && refEq(result.causes[0], peer.failure))
                @Expect(result.nameserver == Some(peer.nameserver))
            }
            @Expect(peer.exhaustedQueries == 1 && peer.closes == 1)
        } finally { resolver.close() }
    }
}
