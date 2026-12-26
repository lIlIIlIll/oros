package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{DirectMemoryStream, DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, WakeToken}
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.time.MonoTime
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class GenerationSignal {
    private let gate = Monitor()
    private var set = false
    func open(): Unit { synchronized(gate) { set = true; gate.notifyAll() } }
    func wait(): Unit {
        let deadline = MonoTime.now() + 5 * Duration.second
        synchronized(gate) {
            while (!set) {
                let remaining = deadline - MonoTime.now()
                if (remaining <= Duration.Zero) { throw IllegalStateException("missing generation witness") }
                gate.wait(timeout: remaining)
            }
        }
    }
}

@When[test]
private class GenerationWire <: DirectReader & DirectWriter & DirectResource {
    private let input: DirectMemoryStream
    private let output = DirectMemoryStream()
    public let closes = AtomicInt64(0)
    public let aborts = AtomicInt64(0)
    var onAbort: () -> Unit = { => () }
    var beforeRead: () -> Unit = { => () }
    private let time: Clock

    init(reply: String, time: Clock) {
        input = DirectMemoryStream.fromBytes(ByteView(reply))
        this.time = time
    }
    public prop clock: Clock { get() { time } }
    public func read(to: Array<Byte>, options!: IOOptions): Int64 {
        options.checkActive(clock)
        beforeRead()
        input.read(to)
    }
    public func write(from: ByteView, options!: IOOptions): Int64 { options.checkActive(clock); output.write(from) }
    public func isClosed(): Bool { closes.load() + aborts.load() != 0 }
    public func close(options!: IOOptions): Unit { options.checkActive(clock); closes.fetchAdd(1); () }
    public func abort(): Unit { onAbort(); aborts.fetchAdd(1); () }
    func sent(): String { String.fromUtf8(output.toArray()) }
}

@When[test]
private class GenerationRoute <: HttpConnectionAssembly {
    let wire: GenerationWire
    let assemblies = AtomicInt64(0)
    var start: () -> Unit = { => () }
    init(reply: String, time!: Clock = ManualClock()) { wire = GenerationWire(reply, time) }
    public prop clock: Clock { get() { wire.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        assemblies.fetchAdd(1)
        start()
        HttpDuplex(wire, wire, wire)
    }
    func client(readSize!: Int64 = 8192): HttpClient {
        HttpClient(HttpRoute(this), readSize: readSize, poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1,
            maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1, maximumWaiters: 1)))
    }
}

@When[test]
private class GenerationPublicationClock <: Clock {
    let base = ManualClock()
    var duringSample: ?() -> Unit = None

    public func now(): MonotonicInstant {
        let sample = base.now()
        if (let Some(action) <- duringSample) {
            duringSample = None
            action()
        }
        sample
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { base.scheduleWake(at, onDue) }
}

@When[test]
private let generationUrl = "http://example.test/channel"
@When[test]
private let generationReply = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nold"
@When[test]
private let generationUpgradeReply = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: test-wire\r\n\r\nold"

@When[test]
private func generationRequest(): Http1ClientRequest { Http1ClientRequest(HttpMethod("GET")) }

@When[test]
private func generationUpgrade(): Http1ClientRequest {
    let headers = HttpHeaders.builder()
    headers.add("Connection", "upgrade")
    headers.add("Upgrade", "test-wire")
    Http1ClientRequest(HttpMethod("GET"), headers: headers.build())
}

@When[test]
@Test
class Http1GenerationRetirementTest {
    @TestCase
    func gracefulSealLetsAnAlreadyStartedAssemblyPublishButNeverReuse(): Unit {
        let route = GenerationRoute(generationReply)
        let client = route.client()
        let entered = GenerationSignal()
        let resume = GenerationSignal()
        route.start = { => entered.open(); resume.wait() }
        let request = spawnScoped { client.request(generationUrl, generationRequest()) }
        let receipt = try {
            entered.wait()
            let drain = client.retireGeneration(HttpPoolRetirementMode.Graceful)
            @Expect(!drain.isRetired)
            @AssertThrows[HttpAssemblyException](client.request(generationUrl, generationRequest()))
            @Expect(route.assemblies.load(), 1)
            let stopped = CancellationSource()
            stopped.cancel()
            let failure = @AssertThrows[IOException](drain.awaitRetired(options: IOOptions(token: stopped.token)))
            @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
            drain
        } finally { resume.open() }
        let response = request.await()
        @Expect(!receipt.isRetired && !route.wire.isClosed())
        let body = Array<Byte>(3, repeat: 0)
        @Assert(response.body.read(body), 3)
        @Expect(String.fromUtf8(body), "old")
        @Expect(response.release() == Http1Release.Discarded)
        receipt.awaitRetired()
        @Expect(route.wire.closes.load(), 1)
        @Expect(refEq(receipt, client.retireGeneration(HttpPoolRetirementMode.Graceful)))
        client.close()
    }

    @TestCase
    func idleDrainUsesAbortWhenSecurityAlreadySealedTheGeneration(): Unit {
        let route = GenerationRoute(generationReply)
        let client = route.client()
        let response = client.request(generationUrl, generationRequest())
        @Assert(response.body.read(Array<Byte>(3, repeat: 0)), 3)
        @Expect(response.release() == Http1Release.Reusable)
        let sealed = GenerationSignal()
        let resume = GenerationSignal()
        client.testPoolBoundary { at => if (at == "revoke") { sealed.open(); resume.wait() } }
        let revoking = spawnScoped { client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement) }
        let receipt = try {
            sealed.wait()
            let graceful = client.retireGeneration(HttpPoolRetirementMode.Graceful)
            @Expect(route.wire.closes.load(), 0)
            @Expect(route.wire.aborts.load(), 1)
            @Expect(!graceful.isRetired)
            graceful
        } finally { resume.open() }
        @Expect(refEq(receipt, revoking.await()))
        receipt.awaitRetired()
    }

    @TestCase
    func securityLatchRejectsPrefetchedReadsBeforeLowerAbortAndKeepsPhysicalCharge(): Unit {
        let route = GenerationRoute(generationReply)
        let client = route.client()
        let response = client.request(generationUrl, generationRequest())
        let drain = client.retireGeneration(HttpPoolRetirementMode.Graceful)
        let fenced = GenerationSignal()
        let act = GenerationSignal()
        let lower = GenerationSignal()
        let end = GenerationSignal()
        client.testPoolBoundary { at => if (at == "revoke") { fenced.open(); act.wait() } }
        route.wire.onAbort = { => lower.open(); end.wait() }
        let revoker = spawnScoped { client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement) }
        try {
            fenced.wait()
            @Expect(!route.wire.isClosed() && !drain.isRetired)
            let destination: Array<Byte> = [b'X', b'Y']
            let read = @AssertThrows[IOException](response.body.read(destination))
            @Expect(read.kind == IOErrorKind.Closed && read.transferred == 0)
            @Expect(String.fromUtf8(destination), "XY")
            @Expect(@AssertThrows[IOException](response.body.read([])).kind == IOErrorKind.Closed)
            act.open()
            lower.wait()
            @Expect(!drain.isRetired)
        } finally { act.open(); end.open() }
        @Expect(refEq(revoker.await(), drain))
        drain.awaitRetired()
        @Expect(route.wire.aborts.load(), 1)
        @Expect(route.wire.closes.load(), 0)
        client.close()
    }

    @TestCase
    func securityWinsAgainstAFormedButNotTransferred101(): Unit {
        let route = GenerationRoute(generationUpgradeReply)
        let client = route.client()
        let formed = GenerationSignal()
        let fence = GenerationSignal()
        let settle = GenerationSignal()
        client.testPoolBoundary { at =>
            if (at == "transfer") { formed.open(); settle.wait() }
            if (at == "revoke") { fence.open() }
        }
        let exchange = spawnScoped { @AssertThrows[HttpAssemblyException](client.upgrade(generationUrl, generationUpgrade())) }
        formed.wait()
        let revoker = spawnScoped { client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement) }
        try { fence.wait() } finally { settle.open() }
        @Expect(exchange.await().code == HttpAssemblyErrorCode.MessageFailed)
        revoker.await().awaitRetired()
        @Expect(route.wire.aborts.load(), 1)
        client.close()
    }

    @TestCase
    func stoppedCallerAtFinalTransferKeepsFirstFailureAndAbortsTheUnpublishedWire(): Unit {
        let route = GenerationRoute(generationUpgradeReply)
        let client = route.client()
        let formed = GenerationSignal()
        let settle = GenerationSignal()
        let stop = CancellationSource()
        let abortFailure = IllegalStateException("lower rollback diagnostic")
        route.wire.onAbort = { => throw abortFailure }
        client.testPoolBoundary { at => if (at == "transfer") { formed.open(); settle.wait() } }
        let exchange = spawnScoped {
            @AssertThrows[Http1ExchangeRetirementFailure](client.upgrade(generationUrl, generationUpgrade(),
                options: IOOptions(token: stop.token)))
        }
        formed.wait()
        try { stop.cancel() } finally { settle.open() }
        let failure = exchange.await()
        let primary = (failure.primary as IOException).getOrThrow()
        @Expect(primary.kind == IOErrorKind.Cancelled && primary.transferred == 0)
        let cleanup = @AssertThrows[IllegalStateException](failure.rethrowRetirement())
        @Expect(refEq(cleanup, abortFailure))
        let drain = client.retireGeneration(HttpPoolRetirementMode.Graceful)
        @Expect(!drain.isRetired && route.assemblies.load() == 1)
    }

    @TestCase
    func expiredCallerAtFinalConnectTransferNeverReceivesTheTunnel(): Unit {
        let route = GenerationRoute("HTTP/1.1 204 No Content\r\n\r\nold")
        let client = route.client()
        let formed = GenerationSignal()
        let settle = GenerationSignal()
        let clock = (route.clock as ManualClock).getOrThrow()
        let options = IOOptions(deadline: Some(clock.now() + Duration.second))
        client.testPoolBoundary { at => if (at == "transfer") { formed.open(); settle.wait() } }
        let result = spawnScoped { @AssertThrows[IOException](client.connect(generationUrl, options: options)) }
        formed.wait()
        try { clock.advance(Duration.second) } finally { settle.open() }
        let failure = result.await()
        @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
        @Expect(route.wire.aborts.load(), 1)
        client.retireGeneration(HttpPoolRetirementMode.Graceful).awaitRetired()
    }

    @TestCase
    func transferResamplesWhenAdmissionChangesDuringItsLastClockRead(): Unit {
        let clock = GenerationPublicationClock()
        let route = GenerationRoute("HTTP/1.1 204 No Content\r\n\r\nold", time: clock)
        let client = route.client()
        let due = clock.now() + Duration.second
        client.testPoolBoundary { at =>
            if (at == "transfer") {
                clock.duringSample = Some({ =>
                    client.retire()
                    clock.base.advance(Duration.second)
                })
            }
        }
        let failure = @AssertThrows[IOException](client.connect(generationUrl, options: IOOptions(deadline: Some(due))))
        @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
        @Expect(route.wire.aborts.load(), 1)
        client.retireGeneration(HttpPoolRetirementMode.Graceful).awaitRetired()
    }

    @TestCase
    func stoppedCallerAtFinalRefusalDeliveryDoesNotReceiveAResponse(): Unit {
        let route = GenerationRoute("HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 6\r\n\r\ndenied")
        let client = route.client()
        let formed = GenerationSignal()
        let settle = GenerationSignal()
        let stop = CancellationSource()
        client.testPoolBoundary { at => if (at == "deliver") { formed.open(); settle.wait() } }
        let waiting = spawnScoped {
            @AssertThrows[IOException](client.connect(generationUrl, options: IOOptions(token: stop.token)))
        }
        formed.wait()
        try { stop.cancel() } finally { settle.open() }
        let failure = waiting.await()
        @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
        @Expect(route.wire.aborts.load(), 1)
        client.retireGeneration(HttpPoolRetirementMode.Graceful).awaitRetired()
    }

    @TestCase
    func transferred101KeepsBothDirectionsAndReturnsTheLastChargeItself(): Unit {
        let route = GenerationRoute(generationUpgradeReply)
        let client = route.client()
        let response = client.upgrade(generationUrl, generationUpgrade())
        let tunnel = match (response) {
            case Http1UpgradeResult.Upgraded(_, _, owned, _) => owned
            case _ => throw IllegalStateException("expected switched ownership")
        }
        let retirement = client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement)
        client.close()
        @Expect(!retirement.isRetired && !route.wire.isClosed())
        let destination = Array<Byte>(3, repeat: 0)
        @Assert(tunnel.duplex.reader.read(destination, options: IOOptions()), 3)
        @Expect(String.fromUtf8(destination), "old")
        @Assert(tunnel.duplex.writer.write(ByteView("NEW"), options: IOOptions()), 3)
        @Expect(route.wire.sent().endsWith("\r\n\r\nNEW"))
        tunnel.close()
        retirement.awaitRetired()
        @Expect(retirement.isRetired && route.wire.closes.load() == 1)
    }

    @TestCase
    func alreadyCompletedGenerationProofStaysTrueDuringSubsequentClientClose(): Unit {
        let route = GenerationRoute(generationReply)
        let client = route.client()
        let receipt = client.retireGeneration(HttpPoolRetirementMode.Graceful)
        @Assert(receipt.isRetired)
        let closing = GenerationSignal()
        let resume = GenerationSignal()
        client.testPoolBoundary { at => if (at == "close") { closing.open(); resume.wait() } }
        let close = spawnScoped { client.close() }
        try {
            closing.wait()
            @Expect(receipt.isRetired)
            let cancelled = CancellationSource()
            cancelled.cancel()
            receipt.awaitRetired(options: IOOptions(token: cancelled.token))
        } finally { resume.open() }
        close.await()
    }

    @TestCase
    func releaseAfterTheSecurityLatchAbortsBothKindsOfCompletedResponse(): Unit {
        for (directive in ["", "Connection: close\r\n"]) {
            let route = GenerationRoute("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n${directive}\r\nold")
            let client = route.client()
            let response = client.request(generationUrl, generationRequest())
            @Assert(response.body.read(Array<Byte>(3, repeat: 0)), 3)
            let fenced = GenerationSignal()
            let resume = GenerationSignal()
            client.testPoolBoundary { at => if (at == "revoke") { fenced.open(); resume.wait() } }
            let security = spawnScoped { client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement) }
            try {
                fenced.wait()
                @Expect(response.release() == Http1Release.Discarded)
                @Expect(route.wire.aborts.load(), 1)
                @Expect(route.wire.closes.load(), 0)
            } finally { resume.open() }
            security.await().awaitRetired()
            client.close()
        }
    }

    @TestCase
    func aLowerBodyReadCannotWaitForTheReceiptItStillOwns(): Unit {
        let route = GenerationRoute(generationReply)
        let client = route.client(readSize: generationReply.size - 3)
        let response = client.request(generationUrl, generationRequest())
        let receipt = client.retireGeneration(HttpPoolRetirementMode.Graceful)
        let stop = CancellationSource()
        stop.cancel()
        let readReentry = AtomicInt64(0)
        route.wire.beforeRead = { =>
            let _ = @AssertThrows[IllegalStateException](receipt.awaitRetired(options: IOOptions(token: stop.token)))
            readReentry.fetchAdd(1)
            ()
        }
        let payload = Array<Byte>(3, repeat: 0)
        @Assert(response.body.read(payload), 3)
        @Expect(payload == [b'o', b'l', b'd'] && readReentry.load() == 1)
        @Expect(response.release() == Http1Release.Discarded)
        receipt.awaitRetired()
        client.close()
    }

    @TestCase
    func aTransferredLowerTerminalCannotWaitForItsOwnGenerationCharge(): Unit {
        let route = GenerationRoute(generationUpgradeReply)
        let client = route.client()
        let tunnel = match (client.upgrade(generationUrl, generationUpgrade())) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case _ => throw IllegalStateException("expected transfer before generation retirement")
        }
        let receipt = client.retireGeneration(HttpPoolRetirementMode.Graceful)
        let stop = CancellationSource()
        stop.cancel()
        route.wire.onAbort = { =>
            @Expect(!receipt.isRetired)
            let _ = @AssertThrows[IllegalStateException](receipt.awaitRetired(options: IOOptions(token: stop.token)))
        }
        tunnel.abort()
        receipt.awaitRetired()
        @Expect(route.wire.aborts.load(), 1)
        client.close()
    }
}
