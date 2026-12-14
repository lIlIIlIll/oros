package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.CancellationSource
@When[test]
import oros.io.{DirectMemoryStream, DirectReader, DirectResource, DirectWriter, IOFailureReason, IOErrorKind,
    IOException, IOOptions}
@When[test]
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.Clock
@When[test]
import std.unittest.testmacro.*

@When[test]
private class RejectedAttempt <: HttpConnectionAssembly {
    let time = ManualClock()
    let failure: Exception
    var attempts: Int64 = 0
    var afterStart: () -> Unit = { => () }

    init(failure: Exception) { this.failure = failure }
    public prop clock: Clock { get() { time } }

    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        attempts++
        afterStart()
        throw failure
    }
}

@When[test]
@Test
func rootStopKeepsTheFirstFailureAndPreventsAnotherRetryAdmission(): Unit {
    for (cancel in [false, true]) {
        let failure = NetworkIOException(NetworkPhase.TcpConnect, NetworkErrorCode.ConnectRefused, IOErrorKind.Other, 0)
        let route = RejectedAttempt(failure)
        let stop = CancellationSource()
        let options = IOOptions(token: stop.token, deadline: Some(route.time.now() + Duration.second))
        route.afterStart = { => if (cancel) { stop.cancel() } else { route.time.advance(Duration.second) } }
        checkRetryAttempts(route, options, 1)
    }
}

@When[test]
@Test
func genericAndMisplacedTransportErrorsDoNotAuthorizeReplay(): Unit {
    let wrongPhase = NetworkIOException(NetworkPhase.HttpHeaders, NetworkErrorCode.ConnectRefused, IOErrorKind.Other, 0)
    for (failure in [Exception("unclassified"), wrongPhase, IOException(IOErrorKind.TimedOut, 0)]) {
        checkRetryAttempts(RejectedAttempt(failure), IOOptions(), 1)
    }
}

@When[test]
@Test
func onlyADecidedTemporaryLookupIsEligibleForNetworkDnsRetry(): Unit {
    let temporary = NetworkIOException(NetworkPhase.Dns, NetworkErrorCode.TemporaryFailure, IOErrorKind.Other, 0)
    let wrongPhase = NetworkIOException(NetworkPhase.TcpRead, NetworkErrorCode.TemporaryFailure, IOErrorKind.Other, 0)
    let stopped = NetworkIOException(NetworkPhase.Dns, NetworkErrorCode.TemporaryFailure, IOErrorKind.TimedOut, 0)
    let permanent = NetworkIOException(NetworkPhase.Dns, NetworkErrorCode.NameNotFound, IOErrorKind.Other, 0)
    checkRetryAttempts(RejectedAttempt(temporary), IOOptions(), 3)
    for (failure in [wrongPhase, stopped, permanent]) {
        checkRetryAttempts(RejectedAttempt(failure), IOOptions(), 1)
    }
}

@When[test]
private func checkRetryAttempts(route: RejectedAttempt, options: IOOptions, expected: Int64): Unit {
    let client = HttpClient(HttpRoute(route))
    try {
        let err = @AssertThrows[Exception](client.request("http://example.test", Http1ClientRequest(HttpMethod("GET")),
            options: options, retry: Some(HttpRetryPolicy(maximumAttempts: 3))))
        @Expect(refEq(err, route.failure) && route.attempts == expected)
    } finally { client.close() }
}

@When[test]
private class RetryUploadWire <: DirectReader & DirectWriter & DirectResource {
    private let stopAfter: ?Int64
    private let input = DirectMemoryStream.fromBytes(ByteView("HTTP/1.1 204 No Content\r\n\r\n"))
    private let output = DirectMemoryStream()
    private var wroteHead = false
    private var retired = false
    var bodyProgress: Int64 = 0

    init(stopAfter: ?Int64) { this.stopAfter = stopAfter }
    public prop clock: Clock { get() { input.clock } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 { input.read(destination, options: options) }
    public func write(source: ByteView, options!: IOOptions): Int64 {
        if (wroteHead) {
            if (let Some(prefix) <- stopAfter) {
                let _ = output.write(source.slice(0, prefix), options: options)
                bodyProgress += prefix
                throw IOException(IOErrorKind.Other, prefix, IOFailureReason.SocketReset, nativeStatus: 104)
            }
            bodyProgress += source.size
        }
        wroteHead = true
        output.write(source, options: options)
    }
    public func isClosed(): Bool { retired }
    public func close(options!: IOOptions): Unit { retired = true }
    public func abort(): Unit { retired = true }
    func wireText(): String { String.fromUtf8(output.toArray()) }
}

@When[test]
private class RetryUploadRoute <: HttpConnectionAssembly {
    let original: RetryUploadWire
    let replacement = RetryUploadWire(None)
    var attempts = 0

    init(prefix: ?Int64) { original = RetryUploadWire(prefix) }
    public prop clock: Clock { get() { original.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        options.checkActive(clock)
        attempts++
        let wire = if (attempts == 1) { original } else {
            if (attempts != 2 || !original.isClosed()) { throw IllegalStateException("replay before prior abort") }
            replacement
        }
        HttpDuplex(wire, wire, wire)
    }
}

@When[test]
private class FailingRetryProducer <: DirectReader {
    private let time: Clock
    let failure = IOException(IOErrorKind.Other, 0, IOFailureReason.SocketReset, nativeStatus: 104)
    init(time: Clock) { this.time = time }
    public prop clock: Clock { get() { time } }
    public func read(_: Array<Byte>, options!: IOOptions): Int64 {
        options.checkActive(time)
        throw failure
    }
}

@When[test]
@Test
func retryReopensOnlyAnEligibleUploadAndRestartsAtItsFirstPayloadByte(): Unit {
    for (chunked in [false, true]) {
        let prefix: Int64 = if (chunked) { 5 } else { 2 }
        let route = RetryUploadRoute(Some(prefix))
        let length: ?Int64 = if (chunked) { None } else { Some(4) }
        let opens = [0i64]
        let request = Http1ClientRequest(HttpMethod("PUT"), body: Some(Http1MessageBody(length, { =>
            opens[0]++
            DirectMemoryStream.fromBytes(ByteView("data"))
        }, ownership: HttpBodyOwnership.Replayable)))
        let client = HttpClient(HttpRoute(route))
        try {
            let response = client.request("http://example.test/upload", request, retry: Some(HttpRetryPolicy()))
            @Expect(response.head.status, 204)
            @Expect(opens[0] == 2 && route.attempts == 2 && route.original.isClosed())
            @Expect(route.original.bodyProgress, prefix)
            @Expect(route.replacement.wireText().endsWith(if (chunked) { "\r\n\r\n4\r\ndata\r\n0\r\n\r\n" }
                else { "\r\n\r\ndata" }))
            let _ = response.release()
        } finally { client.close() }
    }
}

@When[test]
@Test
func producerSocketShapedFailureDoesNotReplayAndWireFailuresRetainOnlyPayloadProgress(): Unit {
    let wire = RetryUploadRoute(Some(5))
    let producer = RetryUploadRoute(None)
    checkUploadError(wire, { => DirectMemoryStream.fromBytes(ByteView("data")) }, 2)
    let failing = FailingRetryProducer(producer.clock)
    checkUploadError(producer, { => failing }, 0)
    @Expect(wire.original.bodyProgress, 5)
    @Expect(producer.original.bodyProgress, 0)
}

@When[test]
private func checkUploadError(route: RetryUploadRoute, open: () -> DirectReader, expected: Int64): Unit {
    let client = HttpClient(HttpRoute(route))
    let method = if (expected == 0) { "PUT" } else { "POST" }
    let request = Http1ClientRequest(HttpMethod(method),
        body: Some(Http1MessageBody(None, open, ownership: HttpBodyOwnership.Replayable)))
    try {
        let failure = @AssertThrows[IOException](client.request("http://example.test/upload", request,
            retry: Some(HttpRetryPolicy())))
        @Expect(failure.transferred, expected)
        @Expect(failure.nativeStatus, 104)
        @Expect(failure.failureReason == Some(IOFailureReason.SocketReset))
        @Expect(route.attempts == 1 && route.original.isClosed())
    } finally { client.close() }
}
