package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.io.{DirectMemoryStream, DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions,
    pipeDirectOnClock}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.sync.{AtomicBool, AtomicInt64, Monitor}
@When[test]
import std.time.MonoTime
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class ServerSealLatch {
    private let gate = Monitor()
    private var open = false

    func release(): Unit { synchronized(gate) { open = true; gate.notifyAll() } }
    func await(): Unit {
        let due = MonoTime.now() + 3 * Duration.second
        synchronized(gate) {
            while (!open) {
                let remaining = due - MonoTime.now()
                if (remaining <= Duration.Zero) { throw IllegalStateException("missing server seal boundary") }
                gate.wait(timeout: remaining)
            }
        }
    }
}

@When[test]
private class TerminalWitness <: DirectResource {
    private let time: Clock
    let closes = AtomicInt64(0)
    let aborts = AtomicInt64(0)

    init(time: Clock) { this.time = time }
    public prop clock: Clock { get() { time } }
    public func close(options!: IOOptions): Unit { options.checkActive(clock); closes.fetchAdd(1); () }
    public func abort(): Unit { aborts.fetchAdd(1); () }
    public func isClosed(): Bool { closes.load() + aborts.load() > 0 }
}

@When[test]
private class PausedServerWriter <: DirectWriter {
    let captured = DirectMemoryStream()
    let entered = ServerSealLatch()
    let resume = ServerSealLatch()

    public prop clock: Clock { get() { captured.clock } }
    public func write(bytes: ByteView, options!: IOOptions): Int64 {
        entered.release()
        resume.await()
        captured.write(bytes, options: options)
    }
}

@When[test]
private class ServerReaderWitness <: DirectReader {
    let entered = ServerSealLatch()
    private let source: DirectReader

    init(source: DirectReader) { this.source = source }
    public prop clock: Clock { get() { source.clock } }
    public func read(bytes: Array<Byte>, options!: IOOptions): Int64 {
        entered.release()
        source.read(bytes, options: options)
    }
}

@When[test]
private class PausedFailedHead <: DirectReader {
    let entered = ServerSealLatch()
    let resume = ServerSealLatch()
    let failure = IOException(IOErrorKind.Closed, 0, nativeStatus: 71)
    let time = SystemClock()

    public prop clock: Clock { get() { time } }
    public func read(_: Array<Byte>, options!: IOOptions): Int64 {
        // The reader already chose its terminal error; stopping its caller
        // cannot change that outcome while it is being delivered.
        entered.release()
        resume.await()
        throw failure
    }
}

@When[test]
private class PendingSwitchWrite <: DirectWriter {
    let output = DirectMemoryStream()
    let entered = ServerSealLatch()
    let stopping = ServerSealLatch()
    let resume = ServerSealLatch()
    private let commitFirst: Bool

    init(commitFirst: Bool) { this.commitFirst = commitFirst }
    public prop clock: Clock { get() { output.clock } }
    public func write(bytes: ByteView, options!: IOOptions): Int64 {
        let registration = options.token.subscribe(stopping.release)
        try {
            let settled = if (commitFirst) { output.write(bytes, options: options) } else { 0 }
            entered.release()
            resume.await()
            if (commitFirst) { settled } else { output.write(bytes, options: options) }
        } finally { registration.unsubscribe() }
    }
}

@When[test]
private func sealInput(): DirectMemoryStream {
    DirectMemoryStream.fromBytes(ByteView("GET /admitted HTTP/1.1\r\nHost: example.test\r\n\r\n" +
        "GET /not-admitted HTTP/1.1\r\nHost: example.test\r\n\r\n"))
}

@When[test]
private func sealResponse(): Http1ServerResponse {
    Http1ServerResponse(200, body: Some(Http1MessageBody.bytes(ByteView("ending"))))
}

@When[test]
@Test
func sealBeforeFinalHeadAnnouncesCloseAndDoesNotAdmitBufferedRequest(): Unit {
    let input = sealInput()
    let output = DirectMemoryStream()
    let terminal = TerminalWitness(input.clock)
    let server = Http1ServerConnection(HttpDuplex(input, output, terminal), ownership: Http1ConnectionOwnership.Owned)
    try {
        let _ = server.nextRequest().getOrThrow()
        server.sealRequests()
        @Expect(!terminal.isClosed())
        @Expect(server.sendResponse(sealResponse()) == Http1Release.Discarded)
        let bytes = String.fromUtf8(output.toArray())
        @Expect(bytes.contains("Connection: close\r\n") && bytes.endsWith("\r\n\r\nending"))
        @Expect(server.nextRequest().isNone() && terminal.closes.load() == 1 && terminal.aborts.load() == 0)
    } finally { server.close() }
}

@When[test]
@Test
func sealAfterFinalHeadAuthorityDoesNotStopTheResponseWriter(): Unit {
    let input = sealInput()
    let output = PausedServerWriter()
    let terminal = TerminalWitness(input.clock)
    let server = Http1ServerConnection(HttpDuplex(input, output, terminal), ownership: Http1ConnectionOwnership.Owned)
    try {
        let _ = server.nextRequest().getOrThrow()
        let writing = spawnScoped { server.sendResponse(sealResponse()) }
        output.entered.await()
        server.sealRequests()
        @Expect(!terminal.isClosed())
        output.resume.release()
        @Expect(writing.await() == Http1Release.Discarded)
        let bytes = String.fromUtf8(output.captured.toArray())
        @Expect(!bytes.contains("Connection: close\r\n") && bytes.endsWith("\r\n\r\nending"))
        @Expect(server.nextRequest().isNone() && terminal.closes.load() == 1 && terminal.aborts.load() == 0)
    } finally { output.resume.release(); server.close() }
}

@When[test]
@Test
func sealingAPendingHeadReadReturnsTheBorrowWithoutClosingTheOriginalPipe(): Unit {
    spawnScoped {
        let clock = SystemClock()
        let (reader, writer) = pipeDirectOnClock(4, clock)
        let observed = ServerReaderWitness(reader)
        let terminal = TerminalWitness(clock)
        let server = Http1ServerConnection(HttpDuplex(observed, DirectMemoryStream(), terminal))
        try {
            let waiting = spawnScoped { server.nextRequest() }
            observed.entered.await()
            server.sealRequests()
            let stopped = @AssertThrows[IOException](waiting.await())
            @Expect(stopped.kind == IOErrorKind.Cancelled && stopped.transferred == 0)
            @Expect(server.nextRequest().isNone())
            server.close()
            @Expect(!terminal.isClosed())
            @Expect(writer.write(ByteView("next"), options: IOOptions()), 4)
            let bytes = Array<Byte>(4, repeat: 0)
            @Expect(reader.read(bytes, options: IOOptions()), 4)
            @Expect(String.fromUtf8(bytes), "next")
        } finally { server.close(); writer.abort() }
    }.await()
}

@When[test]
@Test
func sealingAReadThatAlreadySettledPreservesItsOriginalFailure(): Unit {
    let input = PausedFailedHead()
    let server = Http1ServerConnection(HttpDuplex(input, DirectMemoryStream(), TerminalWitness(input.clock)))
    try {
        let waiting = spawnScoped { server.nextRequest() }
        input.entered.await()
        server.sealRequests()
        input.resume.release()
        let failure = @AssertThrows[IOException](waiting.await())
        @Expect(refEq(failure, input.failure))
    } finally { input.resume.release(); server.close() }
}

@When[test]
@Test
func closeJoinsTheSwitchAndDoesNotTakeBackACommittedDuplex(): Unit {
    for ((upgrade, commitFirst) in [(true, false), (false, false), (true, true), (false, true)]) {
        let request = if (upgrade) { "GET / HTTP/1.1\r\nHost: example.test\r\nUpgrade: test\r\nConnection: upgrade\r\n" }
            else { "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n" }
        let input = DirectMemoryStream.fromBytes(ByteView(request + "\r\nraw"))
        let output = PendingSwitchWrite(commitFirst)
        let resource = TerminalWitness(input.clock)
        let server = Http1ServerConnection(HttpDuplex(input, output, resource))
        let closed = AtomicBool(false)
        try {
            let _ = server.nextRequest().getOrThrow()
            let switcher = spawnScoped { if (upgrade) { server.completeUpgrade() } else { server.completeConnect() } }
            output.entered.await()
            server.sealRequests()
            let closing = spawnScoped { server.close(); closed.store(true) }
            output.stopping.await()
            @Expect(!closed.load() && !resource.isClosed())
            output.resume.release()
            if (commitFirst) {
                let duplex = switcher.await()
                let got = Array<Byte>(3, repeat: 0)
                @Expect(duplex.reader.read(got, options: IOOptions()) == 3 && String.fromUtf8(got) == "raw")
                @Expect(server.isDetached)
                let line = if (upgrade) { "HTTP/1.1 101" } else { "HTTP/1.1 200" }
                @Expect(String.fromUtf8(output.output.toArray()).startsWith(line))
            } else {
                let failure = @AssertThrows[IOException](switcher.await())
                @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
                @Expect(output.output.toArray().isEmpty() && !server.isDetached)
            }
            closing.await()
            @Expect(!resource.isClosed())
        } finally { output.resume.release(); server.close() }
    }
}
