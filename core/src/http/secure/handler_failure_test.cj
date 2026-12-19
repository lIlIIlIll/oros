/* Adapted from Wirestack src/internal/http1/server_connection_test.cj at
 * d496a242 (Apache-2.0). Oros opts in per handler set. */
package oros.http.secure

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.http.{Http1Release, Http1ServerConnection, HttpDuplex}
@When[test]
import oros.io.{DirectMemoryStream, DirectResource, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.net.{NetworkEvent, NetworkEventBuffer, NetworkEventKind, NetworkEventOutcome,
    NetworkEventSink, NetworkObserver}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class HandlerTerminal <: DirectResource {
    var closed = false
    public prop clock: Clock { get() { SystemClock() } }
    public func close(options!: IOOptions): Unit { closed = true }
    public func abort(): Unit { closed = true }
    public func isClosed(): Bool { closed }
}

@When[test]
private func failingExchange(error: Exception, policy: Http1HandlerFailure,
    observer!: ?NetworkObserver = None): String {
    let get = "GET / HTTP/1.1\r\nHost: example.test\r\n\r\n"
    let input = DirectMemoryStream.fromBytes(ByteView(get + get))
    let output = DirectMemoryStream()
    let connection = Http1ServerConnection(HttpDuplex(input, output, HandlerTerminal()))
    let base = HttpServerHandlers({ _, _ => throw error }, { _, _ => throw error }, http1Failure: policy)
    let handlers = if (let Some(sink) <- observer) { base.observed(sink, input.clock) } else { base }
    try {
        let request = connection.nextRequest().getOrThrow()
        let response = handlers.handleHttp1(connection, request, IOOptions())
        @Expect(connection.sendResponse(response) == Http1Release.Discarded)
        @Expect(connection.nextRequest().isNone())
        String.fromUtf8(output.toArray())
    } finally {
        connection.close()
    }
}

@When[test]
private class ThrowingHandlerSink <: NetworkEventSink {
    let events = NetworkEventBuffer()
    public func emit(event: NetworkEvent): Unit {
        events.emit(event)
        throw IllegalStateException("diagnostic sink failed")
    }
}

@When[test]
@Test
func throwingObserverSeesHandlerFailureBefore500WithoutChangingTheCause(): Unit {
    let sink = ThrowingHandlerSink()
    let observer = NetworkObserver(sink)
    let error = IllegalStateException("application failure")
    let wire = failingExchange(error, Http1HandlerFailure.Respond500, observer: Some(observer))
    @Expect(wire, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    let failure = @AssertThrows[IllegalStateException](
        failingExchange(error, Http1HandlerFailure.Propagate, observer: Some(observer)))
    @Expect(refEq(failure, error))
    let seen = sink.events.drain()
    @Assert(seen.size, 4)
    for (i in [0, 2]) {
        let start = seen[i]
        let end = seen[i + 1]
        @Expect(start.connectionId.isSome() && start.connectionId == end.connectionId)
        @Expect(start.requestId.isSome() && start.requestId == end.requestId)
        @Expect(start.streamId.isNone() && end.streamId.isNone() && start.attemptId.isNone() && end.attemptId.isNone())
        @Expect(match ((start.kind, start.outcome, end.kind, end.outcome)) {
            case (RequestStarted, Started, RequestCompleted, Failed) => true
            case _ => false
        })
    }
    @Expect(seen[0].connectionId != seen[2].connectionId && seen[0].requestId != seen[2].requestId)
}

@When[test]
@Test
func handlerFailureProducesBounded500AndCloses(): Unit {
    let error = IllegalStateException("private handler detail")
    let wire = failingExchange(error, Http1HandlerFailure.Respond500)
    @Expect(wire, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    let propagated = @AssertThrows[IllegalStateException](failingExchange(error, Http1HandlerFailure.Propagate))
    @Expect(refEq(propagated, error))
    for (kind in [IOErrorKind.Cancelled, IOErrorKind.TimedOut, IOErrorKind.Faulted]) {
        let failure = IOException(kind, 2)
        let original = @AssertThrows[IOException](failingExchange(failure, Http1HandlerFailure.Respond500))
        @Expect(refEq(original, failure))
    }
}
