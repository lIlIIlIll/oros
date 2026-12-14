package oros_h2_sse_loopback

import oros.concurrent.spawnScoped
import oros.http.{Http2Connection, HttpDuplex}
import oros.http.sse.{SseEvent, SseWriter}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.getStdOut
import std.net.IPSocketAddress

func serveSse(reset: Bool): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
            try {
                getStdOut().write("${listener.localAddress.port}\n".toArray())
                let options = IOOptions(deadline: Some(net.clock.now() + 8 * Duration.second))
                let peer = listener.accept(options: options)
                let h2 = Http2Connection.server(HttpDuplex.of(peer.views.direct))
                try {
                    h2.start(options: options)
                    if (reset) { publishUntilPeerReset(h2, options) } else { publishEvents(h2, options) }
                    h2.shutdown(options: options)
                } catch (failure: Exception) { h2.abort(); throw failure }
                  catch (failure: Error) { h2.abort(); throw failure }
                finally { h2.finish(options: options) }
            } finally { listener.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func publishEvents(h2: Http2Connection, options: IOOptions): Unit {
    let first = h2.acceptRequest(options: options)
    if (first.awaitRequest().path != "/events") { throw IllegalStateException("missing event request") }
    let producer = SseWriter(maximumBufferBytes: 32, clock: h2.clock)
    let serving = spawnScoped({ => producer.sendHttp2Response(h2, first, options: options) })
    try {
        producer.write(SseEvent("one", lastEventId: "a"), options: options)
        let sibling = h2.acceptRequest(options: options)
        if (sibling.awaitRequest().path != "/sibling") { throw IllegalStateException("missing sibling") }
        h2.sendResponseHead(sibling, 204, endStreamOnHeaders: true, options: options)
        let head = h2.acceptRequest(options: options)
        if (head.awaitRequest().method != "HEAD") { throw IllegalStateException("missing HEAD request") }
        SseWriter(clock: h2.clock).sendHttp2Response(h2, head, options: options)
        producer.write(SseEvent("two", lastEventId: "b"), options: options)
        producer.complete(options: options)
        serving.await()
    } finally { producer.close() }
}

private func publishUntilPeerReset(h2: Http2Connection, options: IOOptions): Unit {
    let first = h2.acceptRequest(options: options)
    if (first.awaitRequest().path != "/events") { throw IllegalStateException("missing event request") }
    let producer = SseWriter(maximumBufferBytes: 32, clock: h2.clock)
    let serving = spawnScoped { =>
        try { producer.sendHttp2Response(h2, first); throw IllegalStateException("peer reset reported success") }
        catch (failure: IOException) {
            let bytes = "event: message\nid: a\ndata: one\n\n".size
            if (failure.kind != IOErrorKind.BrokenPipe || failure.transferred != bytes || !producer.isClosed()) {
                throw failure
            }
            getStdOut().write("reset=BrokenPipe body=${failure.transferred} writerClosed=1\n".toArray())
        }
    }
    try {
        producer.write(SseEvent("one", lastEventId: "a"), options: options)
        let sibling = h2.acceptRequest(options: options)
        if (sibling.awaitRequest().path != "/sibling") { throw IllegalStateException("missing sibling") }
        h2.sendResponseHead(sibling, 204, endStreamOnHeaders: true, options: options)
        serving.await()
    } finally { producer.close() }
}
