package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{DirectBytesReader, DirectReader, DirectWriter, DirectResource, IOErrorKind, IOFailureReason,
    IOException, IOOptions}
@When[test]
import oros.net.{NetworkStage, NetworkTimeoutPolicy}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, MonotonicInstant, WakeToken}
@When[test]
import std.core.Duration
@When[test]
import std.sync.{AtomicBool, AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ExpectClientWire <: DirectReader & DirectWriter & DirectResource {
    let time = ManualClock()
    private let timeSource: Clock
    private let gate = Monitor()
    private let input = ByteBuffer()
    private let output = ByteBuffer()
    private var offset: Int64 = 0
    private var reads: Int64 = 0
    private var writeCalls: Int64 = 0
    private var ended = false
    var beforeRead: () -> Unit = { => () }
    var writeWindow: (ByteView, IOOptions) -> Int64 = { bytes, _ => bytes.size }
    var readStopped: () -> Unit = { => () }

    init(overrideClock!: ?Clock = None) {
        timeSource = if (let Some(source) <- overrideClock) { source } else { time }
    }
    public prop clock: Clock { get() { timeSource } }
    public func isClosed(): Bool { synchronized(gate) { ended } }
    public func close(options!: IOOptions = IOOptions()): Unit { synchronized(gate) { ended = true; gate.notifyAll() } }
    public func abort(): Unit { close() }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        options.checkActive(clock)
        let accepted = writeWindow(source, options)
        @Assert(accepted >= 0 && accepted <= source.size)
        synchronized(gate) {
            output.append(source.slice(0, accepted))
            writeCalls++
            gate.notifyAll()
            accepted
        }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        beforeRead()
        options.withStopNotifications(clock, { =>
            synchronized(gate) { gate.notifyAll() }
            readStopped()
        }, { =>
            synchronized(gate) {
                reads++
                gate.notifyAll()
                while (offset == input.length && !ended) { options.checkActive(clock); gate.wait() }
                options.checkActive(clock)
                let count = min(destination.size, input.length - offset)
                ByteView(input.toArray()).slice(offset, count).copyTo(destination, destinationOffset: 0)
                offset += count
                count
            }
        })
    }

    func publish(bytes: String): Unit {
        synchronized(gate) { input.append(ByteView(bytes)); gate.notifyAll() }
    }

    func awaitReads(required: Int64): Unit {
        synchronized(gate) { while (reads < required) { gate.wait() } }
    }

    func awaitWritten(required: Int64): String {
        synchronized(gate) {
            while (writeCalls < required) { gate.wait() }
            String.fromUtf8(output.toArray())
        }
    }

    func connect(): HttpClientConnection {
        HttpClientConnection(HttpOrigin.parse("http://example.test/"), HttpDuplex(this, this, this))
    }
}

@When[test]
private class ThrowingContinueAlarm <: WakeToken {
    let retired = AtomicBool(false)
    public func cancelWake(): Unit {
        retired.store(true)
        throw IllegalStateException("late soft alarm cleanup")
    }
}

@When[test]
private class PregatedContinueClock <: Clock {
    private let base = ManualClock()
    private let stop: CancellationSource
    private let hard: Bool
    let alarm = ThrowingContinueAlarm()
    let hardAlarm = ThrowingContinueAlarm()
    let hardDeadline: MonotonicInstant
    var owner: ?Thread = None

    init(stop: CancellationSource, hard: Bool) {
        this.stop = stop
        this.hard = hard
        hardDeadline = base.now() + 3 * Duration.second
    }

    public func now(): MonotonicInstant { base.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        if (let Some(caller) <- owner && caller.id != Thread.currentThread.id) {
            return base.scheduleWake(at, onDue)
        }
        if (hard && at == hardDeadline) {
            stop.cancel()
            return hardAlarm
        }
        base.advance(at - base.now())
        onDue()
        if (!hard) { stop.cancel() }
        alarm
    }
}

@When[test]
private class ClockedContinueBody <: DirectReader {
    private let bytes = DirectBytesReader(ByteView("data"))
    private let time: Clock
    init(clock: Clock) { time = clock }
    public prop clock: Clock { get() { time } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.checkActive(clock)
        bytes.read(destination)
    }
}

@When[test]
private class WindowedContinueClock <: Clock {
    let base = ManualClock()
    private let soft: MonotonicInstant
    private let hard: MonotonicInstant
    private let gate = Monitor()
    private let authenticating = ThreadLocal<Bool>()
    private var softInstalled = false
    var beforeHard: () -> Unit = { => () }
    var onAuthentication: () -> Unit = { => () }

    init() {
        soft = base.now() + Duration.second
        hard = soft + Duration.second
    }

    public func now(): MonotonicInstant {
        if (authenticating.get().isSome()) { onAuthentication() }
        base.now()
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        if (at == hard) {
            return base.scheduleWake(at, { =>
                beforeHard()
                authenticating.set(Some(true))
                try { onDue() } finally { authenticating.set(None) }
            })
        }
        let token = base.scheduleWake(at, onDue)
        if (at == soft) { synchronized(gate) { softInstalled = true; gate.notifyAll() } }
        token
    }

    func awaitSoftAlarm(): Unit { synchronized(gate) { while (!softInstalled) { gate.wait() } } }
}

@When[test]
private class ForeignStageSource <: DirectReader {
    private let sourceClock = ManualClock()
    private let gate = Monitor()
    private let onStop: () -> Unit
    private var entered = false
    private var released = false

    init(onStop: () -> Unit) { this.onStop = onStop }
    public prop clock: Clock { get() { sourceClock } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        let subscriber = options.token.subscribe({ =>
            try { onStop() }
            finally { synchronized(gate) { released = true; gate.notifyAll() } }
        })
        try {
            synchronized(gate) {
                entered = true
                gate.notifyAll()
                while (!released) { gate.wait() }
            }
            options.checkActive(clock)
            throw IllegalStateException("held foreign source was not stopped")
        } finally { subscriber.unsubscribe() }
    }

    func awaitRead(): Unit { synchronized(gate) { while (!entered) { gate.wait() } } }
}

@When[test]
private func expectedUpload(wire: ExpectClientWire, opens: AtomicInt64,
    timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), continueWait!: Duration = Duration.second
): Http1ClientRequest {
    let body = Http1MessageBody(Some(4), { =>
        opens.fetchAdd(1)
        ClockedContinueBody(wire.time)
    })
    Http1ClientRequest(HttpMethod("POST"), timeouts, continueWait: continueWait,
        headers: HttpHeaders.builder().add("Expect", "100-ConTinue").build(), body: Some(body))
}

@When[test]
private class ContinueReplayRoutes <: HttpConnectionAssembly {
    let original = ExpectClientWire()
    let replacement: ExpectClientWire
    let attempts = AtomicInt64(0)

    init() {
        replacement = ExpectClientWire(overrideClock: Some(original.clock))
        replacement.publish("HTTP/1.1 100 Continue\r\n\r\n")
        replacement.writeWindow = { bytes, _ =>
            if (bytes.size == 4) { replacement.publish("HTTP/1.1 204 No Content\r\n\r\n") }
            bytes.size
        }
    }
    public prop clock: Clock { get() { original.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        let attempt = attempts.fetchAdd(1)
        if (attempt == 0) { return HttpDuplex(original, original, original) }
        if (attempt != 1 || !original.isClosed()) {
            throw IllegalStateException("replacement started before old wire retired")
        }
        HttpDuplex(replacement, replacement, replacement)
    }
}

@When[test]
private class ContinueReplayHold {
    private let gate = Monitor()
    private var held = false
    private var opened = false

    func waitInside(): Unit {
        synchronized(gate) {
            held = true
            gate.notifyAll()
            while (!opened) { gate.wait() }
        }
    }
    func awaitHeld(): Unit { synchronized(gate) { while (!held) { gate.wait() } } }
    func release(): Unit { synchronized(gate) { opened = true; gate.notifyAll() } }
}

@When[test]
private class ContinueReplayProducer <: DirectReader {
    let clockValue: Clock
    let held: ContinueReplayHold
    let original = IOException(IOErrorKind.Other, 0, IOFailureReason.SocketReset, nativeStatus: 104)

    init(clock: Clock, held: ContinueReplayHold) { clockValue = clock; this.held = held }
    public prop clock: Clock { get() { clockValue } }
    public func read(_: Array<Byte>, options!: IOOptions): Int64 {
        options.checkActive(clock)
        held.waitInside()
        throw original
    }
}

@When[test]
private func tryContinueReplay(mode: String): Unit {
    let routes = ContinueReplayRoutes()
    let stop = CancellationSource()
    let hold = ContinueReplayHold()
    let producer = ContinueReplayProducer(routes.clock, hold)
    let opens = AtomicInt64(0)
    let open: () -> DirectReader = { =>
        opens.fetchAdd(1)
        if (mode == "producer") { producer } else { ClockedContinueBody(routes.original.time) }
    }
    let body = Http1MessageBody(Some(4), open, ownership: HttpBodyOwnership.Replayable)
    routes.original.writeWindow = { bytes, options =>
        if (bytes.size == 4) { return 2 }
        if (bytes.size == 2) { hold.waitInside(); options.checkActive(routes.clock) }
        bytes.size
    }
    let request = Http1ClientRequest(HttpMethod("PUT"),
        NetworkTimeoutPolicy(responseHeaders: Some(3 * Duration.second)),
        headers: HttpHeaders.builder().add("Expect", "100-continue").build(), body: Some(body))
    let options = IOOptions(token: stop.token, deadline: Some(routes.clock.now() + 10 * Duration.second))
    let retry = HttpRetryPolicy(maximumAttempts: if (mode == "single") { 1 } else { 2 })
    let client = HttpClient(HttpRoute(routes))
    try {
        let exchange = spawnScoped { client.request("http://example.test", request, options: options, retry: Some(retry)) }
        try {
            routes.original.awaitReads(1)
            routes.original.publish("HTTP/1.1 100 Continue\r\n\r\n")
            hold.awaitHeld()
            routes.original.time.advance(3 * Duration.second)
            if (mode == "cancel") { stop.cancel() }
            @Assert(routes.attempts.load() == 1 && opens.load() == 1 && !routes.original.isClosed())
        } finally { hold.release() }
        checkContinueReplay(mode, routes, opens, producer.original, { => exchange.await() })
    } finally { client.close() }
}

@When[test]
private func checkContinueReplay(mode: String, routes: ContinueReplayRoutes, opens: AtomicInt64,
    producerFailure: IOException, awaitResponse: () -> Http1Response): Unit {
    if (mode == "retry") {
        let response = awaitResponse()
        @Assert(response.head.status == 204 && opens.load() == 2 && routes.attempts.load() == 2)
        @Assert(routes.replacement.awaitWritten(2).endsWith("\r\n\r\ndata"))
        let _ = response.release()
    } else {
        let expiry = @AssertThrows[Http1StageTimeout](awaitResponse())
        @Assert(if (let NetworkStage.ResponseHeaders <- expiry.stage) { true } else { false })
        let productionFailed = mode == "producer"
        let accepted: Int64 = if (productionFailed) { 0 } else { 2 }
        @Assert(expiry.transferred == 0 && expiry.interruptedUploadBytes == Some(accepted))
        @Assert(expiry.causes.size == 2)
        let secondary = (expiry.causes[1] as IOException).getOrThrow()
        if (productionFailed) { @Assert(refEq(secondary, producerFailure)) }
        else { @Assert(secondary.kind == IOErrorKind.Cancelled && secondary.transferred == 2) }
        @Assert(opens.load() == 1 && routes.attempts.load() == 1)
    }
    @Assert(routes.original.isClosed())
}

@When[test]
@Test
class Http1ClientContinueTest {
    @TestCase
    func onlyApprovalOpensBodyBeforeTheFallback(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let opens = AtomicInt64(0)
        let exchange = spawnScoped { client.sendRequest(expectedUpload(wire, opens)) }
        wire.awaitReads(1)
        @Assert(opens.load() == 0)
        wire.publish("HTTP/1.1 103 Early Hints\r\n\r\n")
        wire.awaitReads(2)
        @Assert(opens.load() == 0)
        wire.publish("HTTP/1.1 100 Continue\r\n\r\n")
        @Assert(wire.awaitWritten(2).endsWith("\r\n\r\ndata"))
        wire.publish("HTTP/1.1 204 No Content\r\n\r\n")
        let response = exchange.await()
        @Assert(response.head.status == 204u16)
        @Assert(response.interim.size == 2 && response.interim[0].status == 103u16 && response.interim[1].status == 100u16)
        @Assert(opens.load() == 1)
        @Assert(response.release() == Http1Release.Reusable)
    }

    @TestCase
    func finalBeforeApprovalLeavesOneShotUnopenedAndDiscardsConnection(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let opens = AtomicInt64(0)
        let request = expectedUpload(wire, opens)
        let exchange = spawnScoped { client.sendRequest(request) }
        wire.awaitReads(1)
        wire.publish("HTTP/1.1 417 Expectation Failed\r\nContent-Length: 3\r\n\r\nno!")
        let response = exchange.await()
        let reply = Array<Byte>(3, repeat: 0)
        @Assert(response.head.status == 417u16)
        @Assert(response.read(reply) == 3 && String.fromUtf8(reply) == "no!")
        @Assert(opens.load() == 0 && !request.body.getOrThrow().isSpent)
        @Assert(response.release() == Http1Release.Discarded)
        @Assert(wire.isClosed())
    }

    @TestCase
    func softFallbackPreservesPartialResponseAndOriginalDeadline(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let opens = AtomicInt64(0)
        let options = IOOptions(deadline: Some(wire.time.now() + 2 * Duration.second))
        let exchange = spawnScoped { client.sendRequest(expectedUpload(wire, opens), options: options) }
        wire.awaitReads(1)
        wire.publish("HTTP/1.1 20")
        wire.awaitReads(2)
        @Assert(opens.load() == 0)
        wire.time.advance(Duration.second)
        @Assert(wire.awaitWritten(2).endsWith("\r\n\r\ndata"))
        wire.publish("4 No Content\r\n\r\n")
        let response = exchange.await()
        @Assert(response.head.status == 204u16 && response.release() == Http1Release.Reusable)
        @Assert(opens.load() == 1)
    }

    @TestCase
    func hardDeadlineBeforeFallbackDoesNotOpenOrSendBody(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let opens = AtomicInt64(0)
        let options = IOOptions(deadline: Some(wire.time.now() + 500 * Duration.millisecond))
        let exchange = spawnScoped { client.sendRequest(expectedUpload(wire, opens), options: options) }
        wire.awaitReads(1)
        wire.time.advance(500 * Duration.millisecond)
        let error = @AssertThrows[IOException](exchange.await())
        @Assert(error.kind == IOErrorKind.TimedOut && error.transferred == 0)
        @Assert(opens.load() == 0 && wire.isClosed())
    }

    @TestCase
    func softFallbackCannotRestartHardResponseBudget(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let opens = AtomicInt64(0)
        let options = IOOptions(deadline: Some(wire.time.now() + 2 * Duration.second))
        let exchange = spawnScoped { client.sendRequest(expectedUpload(wire, opens), options: options) }
        wire.awaitReads(1)
        wire.time.advance(Duration.second)
        @Assert(wire.awaitWritten(2).endsWith("\r\n\r\ndata"))
        wire.time.advance(Duration.second)
        let error = @AssertThrows[IOException](exchange.await())
        @Assert(error.kind == IOErrorKind.TimedOut && error.transferred == 0)
        @Assert(opens.load() == 1 && wire.isClosed())
    }

    @TestCase
    func cancellingOwnerScopeStopsTheParserWithoutUploading(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let opens = AtomicInt64(0)
        let exchange = spawnScoped { client.sendRequest(expectedUpload(wire, opens)) }
        wire.awaitReads(1)
        exchange.requestCancel()
        let error = @AssertThrows[IOException](exchange.await())
        @Assert(error.kind == IOErrorKind.Cancelled && error.transferred == 0)
        @Assert(opens.load() == 0 && wire.isClosed())
    }

    @TestCase
    func responseParserCallbackMayNotCloseOrDiscardItsExchange(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let refused = AtomicInt64(0)
        wire.beforeRead = { =>
            for (aborting in [false, true]) {
                try {
                    if (aborting) { client.discard() } else { client.close() }
                } catch (_: IllegalStateException) { refused.fetchAdd(1) }
            }
        }
        wire.publish("HTTP/1.1 417 Expectation Failed\r\nContent-Length: 0\r\n\r\n")
        let opens = AtomicInt64(0)
        let response = spawnScoped { client.sendRequest(expectedUpload(wire, opens)) }.await()
        @Assert(response.head.status == 417u16 && refused.load() == 2 && opens.load() == 0)
        @Assert(response.release() == Http1Release.Discarded)
    }

    @TestCase
    func malformedResponseWhileOpenerRunsRetainsTheParseError(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let gate = Monitor()
        let opening = AtomicBool(false)
        let failed = AtomicBool(false)
        client.observeHeadFailureForTest({ =>
            synchronized(gate) { failed.store(true); gate.notifyAll() }
        })
        let body = Http1MessageBody(Some(4), { =>
            synchronized(gate) {
                opening.store(true)
                gate.notifyAll()
                while (!failed.load()) { gate.wait() }
            }
            ClockedContinueBody(wire.clock)
        })
        let request = Http1ClientRequest(HttpMethod("POST"),
            headers: HttpHeaders.builder().add("Expect", "100-continue").build(), body: Some(body))
        let exchange = spawnScoped { client.sendRequest(request) }
        wire.publish("HTTP/1.1 100 Continue\r\n\r\n")
        synchronized(gate) { while (!opening.load()) { gate.wait() } }
        wire.publish("invalid response line\r\n\r\n")
        let _ = @AssertThrows[Http1ParseException](exchange.await())
        @Assert(wire.awaitWritten(1).endsWith("\r\n\r\n"))
        @Assert(wire.isClosed())
    }

    @TestCase
    func readyAlarmCleanupDoesNotReplacePublishedCancellation(): Unit {
        for (hard in [false, true]) {
            let stop = CancellationSource()
            let time = PregatedContinueClock(stop, hard)
            let wire = ExpectClientWire(overrideClock: Some(time))
            let client = wire.connect()
            let opens = AtomicInt64(0)
            let exchange = spawnScoped {
                time.owner = Some(Thread.currentThread)
                let deadline = if (hard) { Some(time.hardDeadline) } else { None<MonotonicInstant> }
                client.sendRequest(expectedUpload(wire, opens), options: IOOptions(token: stop.token, deadline: deadline))
            }
            let error = @AssertThrows[IOException](exchange.await())
            @Assert(error.kind == IOErrorKind.Cancelled && error.transferred == 0)
            @Assert(time.alarm.retired.load() && time.hardAlarm.retired.load() == hard)
            @Assert(opens.load() == 0 && wire.isClosed())
        }
    }

    @TestCase
    func requestWriteCapSpansHeadAndExactBodyPrefixWithForeignClockSource(): Unit {
        let wire = ExpectClientWire()
        let start = wire.time.now()
        wire.writeWindow = { bytes, options =>
            @Assert(options.deadline == Some(start + 2 * Duration.second))
            if (bytes.size > 4) {
                wire.time.advance(Duration.second)
                bytes.size
            } else if (bytes.size == 4) {
                2
            } else {
                wire.time.advance(Duration.second)
                options.checkActive(wire.clock)
                throw IllegalStateException("the body write deadline was restarted")
            }
        }
        let request = Http1ClientRequest(HttpMethod("POST"), NetworkTimeoutPolicy(requestWrite: Some(2 * Duration.second)),
            body: Some(Http1MessageBody.bytes(ByteView("data"))))
        let client = wire.connect()
        let failure = @AssertThrows[Http1StageTimeout](spawnScoped { client.sendRequest(request) }.await())
        @Assert(if (let NetworkStage.RequestWrite <- failure.stage) { true } else { false })
        @Assert(failure.kind == IOErrorKind.TimedOut && failure.transferred == 2 &&
            failure.interruptedUploadBytes.isNone() && wire.isClosed())
        @Assert(wire.awaitWritten(2).endsWith("\r\n\r\nda"))
    }

    @TestCase
    func responseDeadlineStartsAfterOrdinaryUploadAndDoesNotRelabelNativeTimeout(): Unit {
        for (independent in [false, true]) {
            let wire = ExpectClientWire()
            let start = wire.time.now()
            let native = IOException(IOErrorKind.TimedOut, 0, nativeStatus: 110)
            wire.writeWindow = { bytes, _ => wire.time.advance(Duration.second); bytes.size }
            if (independent) { wire.beforeRead = { => wire.time.advance(2 * Duration.second); throw native } }
            let request = Http1ClientRequest(HttpMethod("POST"),
                NetworkTimeoutPolicy(responseHeaders: Some(2 * Duration.second)),
                body: Some(Http1MessageBody.bytes(ByteView("data"))))
            let client = wire.connect()
            let exchange = spawnScoped { client.sendRequest(request) }
            if (!independent) {
                wire.awaitReads(1)
                @Assert(wire.time.now() == start + 2 * Duration.second)
                wire.time.advance(Duration.second)
                wire.publish("HTTP/1.1 103 Early Hints\r\n\r\n")
                wire.awaitReads(2)
                wire.time.advance(Duration.second)
                let error = @AssertThrows[Http1StageTimeout](exchange.await())
                @Assert(if (let NetworkStage.ResponseHeaders <- error.stage) { true } else { false })
                @Assert(error.transferred == 0 && error.interruptedUploadBytes.isNone())
            } else {
                let error = @AssertThrows[IOException](exchange.await())
                @Assert(refEq(error, native))
            }
            @Assert(wire.awaitWritten(2).endsWith("\r\n\r\ndata") && wire.isClosed())
        }
    }

    @TestCase
    func responseHardDeadlineBeatsSoftFallbackWithoutOpeningBody(): Unit {
        for (callerTies in [false, true]) {
            let wire = ExpectClientWire()
            let client = wire.connect()
            let opens = AtomicInt64(0)
            let request = expectedUpload(wire, opens,
                timeouts: NetworkTimeoutPolicy(responseHeaders: Some(Duration.second)))
            let deadline = if (callerTies) { Some(wire.time.now() + Duration.second) } else { None<MonotonicInstant> }
            let exchange = spawnScoped { client.sendRequest(request, options: IOOptions(deadline: deadline)) }
            wire.awaitReads(1)
            wire.time.advance(Duration.second)
            let error = @AssertThrows[IOException](exchange.await())
            @Assert(error.kind == IOErrorKind.TimedOut && error.transferred == 0)
            @Assert((error as Http1StageTimeout).isSome() != callerTies)
            @Assert(opens.load() == 0 && wire.isClosed())
        }
    }

    @TestCase
    func responseCapInterruptsAndJoinsUploadAfterExactPrefix(): Unit {
        for (approve in [false, true]) {
            let wire = ExpectClientWire()
            let client = wire.connect()
            let opens = AtomicInt64(0)
            let entered = AtomicBool(false)
            let retired = AtomicBool(false)
            let gate = Monitor()
            wire.writeWindow = { bytes, options =>
                if (bytes.size > 4) { return bytes.size }
                if (bytes.size == 4) { return 2 }
                try {
                    options.withStopNotifications(wire.clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
                        synchronized(gate) {
                            entered.store(true)
                            gate.notifyAll()
                            while (true) { options.checkActive(wire.clock); gate.wait() }
                        }
                    })
                    throw IllegalStateException("the incomplete upload lost its cancellation")
                } finally { retired.store(true) }
            }
            let request = expectedUpload(wire, opens,
                timeouts: NetworkTimeoutPolicy(responseHeaders: Some(3 * Duration.second)))
            let exchange = spawnScoped { client.sendRequest(request) }
            wire.awaitReads(1)
            if (approve) { wire.publish("HTTP/1.1 100 Continue\r\n\r\n") }
            else { wire.time.advance(Duration.second) }
            synchronized(gate) { while (!entered.load()) { gate.wait() } }
            @Assert(wire.awaitWritten(2).endsWith("\r\n\r\nda"))
            wire.time.advance((if (approve) { 3 } else { 2 }) * Duration.second)
            let error = @AssertThrows[Http1StageTimeout](exchange.await())
            @Assert(if (let NetworkStage.ResponseHeaders <- error.stage) { true } else { false })
            @Assert(error.transferred == 0 && error.interruptedUploadBytes == Some(2))
            @Assert(retired.load() && opens.load() == 1 && wire.isClosed())
        }
    }

    @TestCase
    func winningResponseCapPreservesOnlyRetiredContinueWriterEvidenceForReplay(): Unit {
        for (mode in ["retry", "single", "cancel", "producer"]) { tryContinueReplay(mode) }
    }

    @TestCase
    func responseCapDoesNotRestartAfterFullyAcceptedContinueUpload(): Unit {
        for (approve in [false, true]) {
            let wire = ExpectClientWire()
            let opens = AtomicInt64(0)
            let start = wire.time.now()
            let originalDue = start + 10 * Duration.millisecond
            wire.writeWindow = { bytes, _ =>
                if (bytes.size == 4) { wire.time.advance(originalDue - wire.time.now() - Duration.millisecond) }
                bytes.size
            }
            let request = expectedUpload(wire, opens, continueWait: 5 * Duration.millisecond,
                timeouts: NetworkTimeoutPolicy(responseHeaders: Some(10 * Duration.millisecond)))
            let client = wire.connect()
            let exchange = spawnScoped {
                client.sendRequest(request, options: IOOptions(deadline: Some(start + Duration.second)))
            }
            wire.awaitReads(1)
            wire.time.advance(if (approve) { 2 * Duration.millisecond } else { 5 * Duration.millisecond })
            if (approve) { wire.publish("HTTP/1.1 100 Continue\r\n\r\n") }
            @Assert(wire.awaitWritten(2).endsWith("\r\n\r\ndata") && opens.load() == 1)
            @Assert(wire.time.now() == originalDue - Duration.millisecond)
            wire.time.advance(Duration.millisecond)
            wire.publish("HTTP/1.1 204 No Content\r\n\r\n")
            let expiry = @AssertThrows[Http1StageTimeout](exchange.await())
            @Assert(if (let NetworkStage.ResponseHeaders <- expiry.stage) { true } else { false })
            @Assert(expiry.kind == IOErrorKind.TimedOut && expiry.transferred == 0 &&
                expiry.interruptedUploadBytes.isNone() && wire.isClosed())
            @Assert(wire.time.now() == originalDue)
        }
    }

    @TestCase
    func expiryWhileOpeningDoesNotClaimProgressFromTheOpenersOwnIo(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let gate = Monitor()
        let opening = AtomicBool(false)
        let release = AtomicBool(false)
        let openerFailure = IOException(IOErrorKind.Other, 91)
        let body = Http1MessageBody(Some(4), { =>
            synchronized(gate) {
                opening.store(true)
                gate.notifyAll()
                while (!release.load()) { gate.wait() }
            }
            throw openerFailure
        })
        let request = Http1ClientRequest(HttpMethod("POST"),
            NetworkTimeoutPolicy(responseHeaders: Some(2 * Duration.second)),
            headers: HttpHeaders.builder().add("Expect", "100-continue").build(), body: Some(body))
        let exchange = spawnScoped { client.sendRequest(request) }
        wire.awaitReads(1)
        wire.publish("HTTP/1.1 100 Continue\r\n\r\n")
        synchronized(gate) { while (!opening.load()) { gate.wait() } }
        try { wire.time.advance(2 * Duration.second) }
        finally { synchronized(gate) { release.store(true); gate.notifyAll() } }
        let expiry = @AssertThrows[Http1StageTimeout](exchange.await())
        @Assert(expiry.transferred == 0 && expiry.interruptedUploadBytes.isNone())
        @Assert(refEq(expiry.causes[1], openerFailure))
        @Assert(wire.awaitWritten(1).endsWith("\r\n\r\n") && wire.isClosed())
    }

    @TestCase
    func foreignStageStopCallbackCannotJoinItsOwnExchange(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let rejected = AtomicBool(false)
        let source = ForeignStageSource({ =>
            let error = @AssertThrows[IllegalStateException](client.close())
            @Assert(error.message, "HTTP stop callback cannot await its own notification")
            rejected.store(true)
        })
        let request = Http1ClientRequest(HttpMethod("POST"),
            NetworkTimeoutPolicy(requestWrite: Some(Duration.second)),
            body: Some(Http1MessageBody(Some(4), { => source })))
        let exchange = spawnScoped { client.sendRequest(request) }
        source.awaitRead()
        wire.time.advance(Duration.second)
        let expiry = @AssertThrows[Http1StageTimeout](exchange.await())
        @Assert(if (let NetworkStage.RequestWrite <- expiry.stage) { true } else { false })
        @Assert(expiry.transferred == 0 && rejected.load() && wire.isClosed())
    }

    @TestCase
    func finalResponseWithinOriginalCapAfterContinuedWriteSucceeds(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let opens = AtomicInt64(0)
        let start = wire.time.now()
        wire.writeWindow = { bytes, _ =>
            wire.time.advance(if (bytes.size > 4) { Duration.second } else { 2 * Duration.second })
            bytes.size
        }
        let request = expectedUpload(wire, opens,
            timeouts: NetworkTimeoutPolicy(responseHeaders: Some(3 * Duration.second)))
        let exchange = spawnScoped { client.sendRequest(request) }
        wire.awaitReads(1)
        wire.publish("HTTP/1.1 100 Continue\r\n\r\n")
        @Assert(wire.awaitWritten(2).endsWith("\r\n\r\ndata"))
        @Assert(wire.time.now() == start + 3 * Duration.second)
        wire.publish("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nyes")
        let response = exchange.await()
        wire.time.advance(Duration.second)
        let bytes = Array<Byte>(3, repeat: 0)
        @Assert(response.head.status == 200u16 && response.read(bytes) == 3 && bytes == [b'y', b'e', b's'])
        @Assert(response.release() == Http1Release.Reusable && opens.load() == 1)
    }

    @TestCase
    func continuedWriteSharesTheHeadDeadlineAndAcceptsNoInFlightPayloadOnExpiry(): Unit {
        let wire = ExpectClientWire()
        let client = wire.connect()
        let opens = AtomicInt64(0)
        let attempted = AtomicBool(false)
        let due = wire.time.now() + 2 * Duration.second
        wire.writeWindow = { bytes, options =>
            @Assert(options.deadline == Some(due))
            wire.time.advance(Duration.second)
            if (bytes.size == 4) {
                attempted.store(true)
                options.checkActive(wire.clock)
                throw IllegalStateException("continued body started a fresh write deadline")
            }
            bytes.size
        }
        let request = expectedUpload(wire, opens,
            timeouts: NetworkTimeoutPolicy(requestWrite: Some(2 * Duration.second)))
        let exchange = spawnScoped { client.sendRequest(request) }
        wire.awaitReads(1)
        wire.publish("HTTP/1.1 100 Continue\r\n\r\n")
        let failure = @AssertThrows[Http1StageTimeout](exchange.await())
        @Assert(if (let NetworkStage.RequestWrite <- failure.stage) { true } else { false })
        @Assert(failure.transferred == 0 && attempted.load() && opens.load() == 1 && wire.time.now() == due)
        @Assert(wire.awaitWritten(1).endsWith("\r\n\r\n") && wire.isClosed())
    }

    @TestCase
    func closingDeliversItsOwnStopWhileAParticipantNotificationIsHeld(): Unit {
        let lease = HttpMessageLease()
        let gate = Monitor()
        let active = AtomicBool(false)
        let held = AtomicBool(false)
        let stopped = AtomicBool(false)
        let release = AtomicBool(false)
        let participant = CancellationSource()
        let subscriber = participant.token.subscribe({ =>
            synchronized(gate) {
                held.store(true)
                gate.notifyAll()
                while (!release.load()) { gate.wait() }
            }
        })
        let exchange = spawnScoped {
            lease.enter()
            try {
                lease.withOptions(IOOptions(), { options =>
                    let child = options.token.subscribe({ => synchronized(gate) { stopped.store(true); gate.notifyAll() } })
                    try {
                        synchronized(gate) {
                            active.store(true)
                            gate.notifyAll()
                            while (!stopped.load()) { gate.wait() }
                        }
                    } finally { child.unsubscribe() }
                })
            } finally { lease.leave() }
        }
        synchronized(gate) { while (!active.load()) { gate.wait() } }
        let notifying = spawn { lease.stopParticipant(participant) }
        synchronized(gate) { while (!held.load()) { gate.wait() } }
        let closing = spawn { lease.end() }
        try { synchronized(gate) { while (!stopped.load()) { gate.wait() } } }
        finally {
            synchronized(gate) { release.store(true); gate.notifyAll() }
            subscriber.unsubscribe()
            notifying.get()
            closing.get()
            exchange.await()
        }
        let failure = @AssertThrows[IOException](lease.enter())
        @Assert(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
    }

    @TestCase
    func closeFromDeadlineClockAuthenticationIsRejectedBeforeStopDelivery(): Unit {
        let clock = WindowedContinueClock()
        let wire = ExpectClientWire(overrideClock: Some(clock))
        let client = wire.connect()
        let rejected = AtomicBool(false)
        clock.onAuthentication = { =>
            let error = @AssertThrows[IllegalStateException](client.close())
            @Assert(error.message, "HTTP stop callback cannot await its own notification")
            rejected.store(true)
        }
        let opens = AtomicInt64(0)
        let request = expectedUpload(wire, opens,
            timeouts: NetworkTimeoutPolicy(responseHeaders: Some(2 * Duration.second)), continueWait: 4 * Duration.second)
        let exchange = spawnScoped { client.sendRequest(request) }
        wire.awaitReads(1)
        clock.base.advance(2 * Duration.second)
        let error = @AssertThrows[Http1StageTimeout](exchange.await())
        @Assert(error.transferred == 0 && rejected.load() && wire.isClosed() && opens.load() == 0)
    }

    @TestCase
    func softWakePublishesObservedHardExpiryWhileItsAlarmIsHeld(): Unit {
        let clock = WindowedContinueClock()
        let wire = ExpectClientWire(overrideClock: Some(clock))
        let client = wire.connect()
        let gate = Monitor()
        let held = AtomicBool(false)
        let release = AtomicBool(false)
        let readStopped = AtomicBool(false)
        clock.beforeHard = { =>
            synchronized(gate) {
                held.store(true)
                gate.notifyAll()
                while (!release.load()) { gate.wait() }
            }
        }
        wire.readStopped = { => synchronized(gate) { readStopped.store(true); gate.notifyAll() } }
        let opens = AtomicInt64(0)
        let request = expectedUpload(wire, opens,
            timeouts: NetworkTimeoutPolicy(responseHeaders: Some(2 * Duration.second)))
        let exchange = spawnScoped { client.sendRequest(request) }
        wire.awaitReads(1)
        clock.awaitSoftAlarm()
        let advance = spawn { clock.base.advance(2 * Duration.second) }
        try {
            synchronized(gate) { while (!held.load() || !readStopped.load()) { gate.wait() } }
            wire.publish("HTTP/1.1 204 No Content\r\n\r\n")
        } finally {
            synchronized(gate) { release.store(true); gate.notifyAll() }
            advance.get()
        }
        let error = @AssertThrows[Http1StageTimeout](exchange.await())
        @Assert(error.transferred == 0 && opens.load() == 0 && wire.isClosed())
    }
}
