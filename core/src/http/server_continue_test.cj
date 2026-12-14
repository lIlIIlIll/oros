package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.core.Duration
@When[test]
import std.sync.{AtomicBool, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private let ContinueHead = "HTTP/1.1 100 Continue\r\n\r\n"

@When[test]
private class ContinuePeer <: DirectReader & DirectWriter & DirectResource {
    private let first: ByteView
    private let upload: ByteView
    private let reply = ByteBuffer()
    private var headOffset = 0
    private var uploadOffset = 0
    var reads = 0
    var failContinue = false
    var firstContinueWrite = 0
    var terminations = 0
    var beforeAbort: () -> Unit = { => () }

    init(head: String, upload!: String = "") {
        first = ByteView(head)
        this.upload = ByteView(upload)
    }

    public prop clock: Clock { get() { SystemClock() } }
    public func isClosed(): Bool { terminations != 0 }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.checkActive(clock)
        reads++
        if (headOffset < first.size) {
            let count = min(destination.size, first.size - headOffset)
            first.slice(headOffset, count).copyTo(destination, destinationOffset: 0)
            headOffset += count
            return count
        }
        if (!text().endsWith(ContinueHead)) { throw IllegalStateException("The peer has not sent any request body") }
        let count = min(destination.size, upload.size - uploadOffset)
        upload.slice(uploadOffset, count).copyTo(destination, destinationOffset: 0)
        uploadOffset += count
        count
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        options.checkActive(clock)
        if (failContinue) {
            if (firstContinueWrite != 0 && reply.length == 0) {
                reply.append(source.slice(0, firstContinueWrite))
                return firstContinueWrite
            }
            let accepted = if (firstContinueWrite == 0) { 5 } else { 2 }
            reply.append(source.slice(0, accepted))
            throw IOException(IOErrorKind.Faulted, accepted, nativeStatus: 5)
        }
        reply.append(source)
        source.size
    }

    public func close(options!: IOOptions = IOOptions()): Unit { terminations++ }
    public func abort(): Unit { beforeAbort(); terminations++ }
    func text(): String { String.fromUtf8(reply.toArray()) }
    func serve(): Http1ServerConnection {
        Http1ServerConnection(HttpDuplex(this, this, this), ownership: Http1ConnectionOwnership.Owned)
    }
}

@When[test]
private let ExpectHead = "POST / HTTP/1.1\r\nHost: example.test\r\nExpect: 100-ConTinue\r\nContent-Length: 3\r\n\r\n"

@Test
class Http1ServerContinueTest {
    @TestCase
    func firstTransportBodyReadSendsOneContinueAfterEarlyHints(): Unit {
        let peer = ContinuePeer(ExpectHead, upload: "abc")
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        @Assert(peer.text() == "")
        @Assert(request.body.read(Array<Byte>(0, repeat: 0)) == 0)
        @Assert(peer.text() == "")
        server.sendInformational(Http1ServerResponse(103u16, reason: "Early Hints"))
        let data = Array<Byte>(3, repeat: 0)
        @Assert(request.body.read(data) == 3)
        @Assert(String.fromUtf8(data) == "abc")
        @Assert(request.body.read(data) == 0)
        server.sendInformational(Http1ServerResponse(100u16, reason: "Continue"))
        @Assert(server.sendResponse(Http1ServerResponse(204u16, reason: "No Content")) == Http1Release.Reusable)
        @Assert(peer.text() == "HTTP/1.1 103 Early Hints\r\n\r\n" + ContinueHead + "HTTP/1.1 204 No Content\r\n\r\n")
        server.close()
    }

    @TestCase
    func explicitContinueSatisfiesTheBodyAndNoDuplicateIsWritten(): Unit {
        let peer = ContinuePeer(ExpectHead, upload: "abc")
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        server.sendInformational(Http1ServerResponse(100u16, reason: "Continue"))
        @Assert(request.body.read(Array<Byte>(3, repeat: 0)) == 3)
        @Assert(peer.text() == ContinueHead)
        server.abort()
    }

    @TestCase
    func finalRefusalDoesNotSendContinueOrPullTheRequestBody(): Unit {
        let peer = ContinuePeer(ExpectHead)
        let server = peer.serve()
        let _ = server.nextRequest().getOrThrow()
        @Assert(server.sendResponse(Http1ServerResponse(417u16, reason: "Expectation Failed")) == Http1Release.Discarded)
        @Assert(peer.reads == 1)
        @Assert(peer.text() == "HTTP/1.1 417 Expectation Failed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        @Assert(peer.terminations == 1)
    }

    @TestCase
    func fullyPrefetchedRequestBodyNeedsNoContinue(): Unit {
        let peer = ContinuePeer(ExpectHead + "abc")
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        let data = Array<Byte>(3, repeat: 0)
        @Assert(request.body.read(data) == 3)
        @Assert(String.fromUtf8(data) == "abc")
        @Assert(peer.text() == "")
        @Assert(peer.reads == 1)
        server.abort()
    }

    @TestCase
    func responseOpenerMayReadTheRequestBeforeTheFinalHeadIsCommitted(): Unit {
        let peer = ContinuePeer(ExpectHead, upload: "abc")
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        let responseBody = Http1MessageBody(Some(3), { =>
            let data = Array<Byte>(3, repeat: 0)
            @Assert(request.body.read(data) == 3)
            Http1MessageBody.bytes(ByteView(data)).open()
        })
        @Assert(server.sendResponse(Http1ServerResponse(200u16, reason: "OK", body: Some(responseBody))) == Http1Release.Reusable)
        @Assert(peer.text() == ContinueHead + "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc")
        server.close()
    }

    @TestCase
    func failedContinuePreservesNativeStatusAndHasZeroPayloadProgress(): Unit {
        let peer = ContinuePeer(ExpectHead, upload: "abc")
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        peer.failContinue = true
        let destination = Array<Byte>(3, repeat: 0xFF)
        try {
            request.body.read(destination)
            throw IllegalStateException("The write fault must fail the request read")
        } catch (error: IOException) {
            @Assert(error.kind == IOErrorKind.Faulted)
            @Assert(error.transferred == 0)
            @Assert(error.nativeStatus == 5)
            let lower = (error.causes[0] as IOException).getOrThrow()
            @Assert(lower.transferred == 5 && lower.nativeStatus == 5)
        }
        @Assert(destination[0] == 0xFF)
        @Assert(peer.reads == 1)
        @Assert(peer.text() == "HTTP/")
        @Assert(peer.terminations == 1)
        @Assert(!server.isReusable)
        try {
            server.sendResponse(Http1ServerResponse(204u16, reason: "No Content"))
            throw IllegalStateException("A partial informational head must forbid any final head")
        } catch (error: HttpAssemblyException) {
            @Assert(error.code == HttpAssemblyErrorCode.MessageFailed)
        }
        server.abort()
        @Assert(peer.terminations == 1)
    }

    @TestCase
    func closingDuringFailedContinueJoinsActualAbort(): Unit {
        let peer = ContinuePeer(ExpectHead, upload: "abc")
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        let gate = Monitor()
        let retiring = AtomicBool(false)
        let release = AtomicBool(false)
        peer.failContinue = true
        peer.beforeAbort = { =>
            synchronized(gate) {
                retiring.store(true)
                gate.notifyAll()
                while (!release.load()) { gate.wait() }
            }
        }
        let read = spawnScoped { request.body.read(Array<Byte>(3, repeat: 0)) }
        synchronized(gate) { while (!retiring.load()) { gate.wait() } }
        try {
            let due = peer.clock.now() - Duration.second
            let error = @AssertThrows[IOException](server.close(options: IOOptions(deadline: Some(due))))
            @Assert(error.kind == IOErrorKind.TimedOut && error.transferred == 0)
        } finally { synchronized(gate) { release.store(true); gate.notifyAll() } }
        let original = @AssertThrows[IOException](read.await())
        @Assert(original.nativeStatus == 5 && original.transferred == 0)
        server.close()
        @Assert(peer.terminations == 1)
    }

    @TestCase
    func automaticContinueRetainsCumulativeHeadPrefixAfterShortWrite(): Unit {
        let peer = ContinuePeer(ExpectHead, upload: "abc")
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        peer.failContinue = true
        peer.firstContinueWrite = 5
        let destination = Array<Byte>(3, repeat: 0xFF)
        let failure = @AssertThrows[IOException](request.body.read(destination))
        @Assert(failure.kind == IOErrorKind.Faulted && failure.transferred == 0 && failure.nativeStatus == 5)
        let head = (failure.causes[0] as IOException).getOrThrow()
        let write = (head.causes[0] as IOException).getOrThrow()
        @Assert(head.transferred == 7 && write.transferred == 2 && write.nativeStatus == 5)
        @Assert(peer.text() == "HTTP/1." && destination == [0xFFu8, 0xFFu8, 0xFFu8] && peer.reads == 1)
        @Assert(peer.terminations == 1 && !server.isReusable)
    }
}
