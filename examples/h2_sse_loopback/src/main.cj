/*
 * Independent h2c consumer of the HTTP/2 SSE reader.
 *
 * This is the external-consumer side of the W6 HTTP/2 SSE contract. It uses only
 * public `oros` API and one selected Linux network provider, and it keeps exactly
 * one TCP connection so that "the sibling finished and the event stream kept
 * going" is a real HTTP/2 multiplexing fact rather than two sockets.
 *
 * Peer contract implemented by `consumer/interop/h2_sse_interop.py` (hyper-h2):
 *   /events   status 200, `content-type: text/event-stream`, then an unbounded
 *             sequence of `id: <n>` / `data: x` events, one every few
 *             milliseconds, and it never ends the stream by itself.
 *   /sibling  a short `content-length: 2` body "ok" that ends while the event
 *             stream is still open.
 *
 * Sequence exercised here (each step's failure names what it lost):
 *   1. read a bounded number of events under a bounded read buffer;
 *   2. finish a sibling on the same connection, then read more events;
 *   3. repeat with the Oros session in place of the raw stream, including the
 *      committed cursor being offered back on a second logical stream;
 *   4. close the session and confirm the connection admits another exchange.
 *
 * Usage: `h2_sse_loopback <port>` where the port is the peer's listener.
 */

package oros_h2_sse_loopback

import std.collection.ArrayList
import oros.concurrent.spawnScoped
import oros.http.{Http2Client, Http2PoolPolicy, HttpCleartextAssembly, HttpRoute, Http2Stream}
import oros.http.sse.{SseHttp2Session, SseSessionPolicy}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine

private const SSE_EVENTS_BEFORE_SIBLING: Int64 = 6
private const SSE_EVENTS_AFTER_SIBLING: Int64 = 6
private const SSE_READ_BUFFER_BYTES: Int64 = 32

private func require(condition: Bool, what: String): Unit {
    if (!condition) { throw IllegalStateException("h2 sse interop: " + what) }
}

/* Reads one SSE event and checks the peer's exact framing: `id: <n>` then
 * `data: x`. The cursor must strictly advance, which is what makes a bounded
 * reader distinguishable from a re-reading one. */
private func expectEvent(session: SseHttp2Session, previous: Int64, what: String): Int64 {
    let event = match (session.nextEvent()) {
        case Some(value) => value
        case None => throw IllegalStateException("h2 sse interop: stream ended during " + what)
    }
    require(event.data == "x", what + " payload")
    require(event.eventType == "message", what + " event type")
    let cursor = sseCursor(event.lastEventId, what)
    require(cursor > previous, what + " cursor did not advance: " + event.lastEventId)
    require(session.lastEventId == event.lastEventId, what + " session cursor disagrees with the event")
    cursor
}

private func sseCursor(text: String, what: String): Int64 {
    require(!text.isEmpty(), what + " event had no cursor")
    var value: Int64 = 0
    for (index in 0..text.size) {
        let byte = text[index]
        require(byte >= 0x30 && byte <= 0x39, what + " cursor was not numeric: " + text)
        value = value * 10 + Int64(byte - 0x30)
    }
    value
}

/* Drains the sibling's whole body and returns it as text. */
private func drainSibling(stream: Http2Stream, options: IOOptions): String {
    let body = stream.reader()
    let buffer = Array<Byte>(8, repeat: 0u8)
    let received = ArrayList<Byte>()
    while (true) {
        let count = body.read(buffer, options: options)
        if (count == 0) { break }
        require(count <= buffer.size, "invalid sibling body progress")
        for (index in 0..count) { received.add(buffer[index]) }
    }
    String.fromUtf8(received.toArray())
}

private func qualify(pool: Http2Client, base: String, options: IOOptions): Unit {
    /* One session over a raw stream: it must survive a sibling completing on the
     * same connection and keep the buffer it reserved at attach time. */
    let wire = pool.openRequest(base + "/events", "GET",
        regular: SseHttp2Session.resumeFields(), endStreamOnHeaders: true, options: options)
    let session = SseHttp2Session.attach(wire, readBufferBytes: SSE_READ_BUFFER_BYTES,
        policy: SseSessionPolicy(maximumDuration: 60 * Duration.second), options: options)
    var cursor: Int64 = 0
    var committed = ""
    try {
        let reserved = session.reservedBufferBytes
        require(reserved >= UInt64(SSE_READ_BUFFER_BYTES), "no read buffer was reserved")
        for (_ in 0..SSE_EVENTS_BEFORE_SIBLING) { cursor = expectEvent(session, cursor, "before-sibling") }
        require(session.reservedBufferBytes == reserved, "the reservation grew with the event count")
        require(session.status == 200, "the retained status was not the peer's")
        require(session.responseHeaders.getOrThrow().first("content-type") == Some("text/event-stream"),
            "the retained head lost its media type")
        require(session.eventCount == SSE_EVENTS_BEFORE_SIBLING, "the event count is wrong")
        require(session.sourceBytesRead > 0, "no wire bytes were accounted")

        /* The sibling is a second logical stream on the same TCP connection. */
        let sibling = pool.openRequest(base + "/sibling", "GET", endStreamOnHeaders: true,
            options: options)
        try { require(drainSibling(sibling, options) == "ok", "the sibling did not deliver its body") }
        finally { sibling.close(options: options) }

        /* The long-lived stream is unaffected by that completion. */
        for (_ in 0..SSE_EVENTS_AFTER_SIBLING) { cursor = expectEvent(session, cursor, "after-sibling") }
        require(!wire.isClosed(), "the sibling's completion released the event stream")
        committed = session.lastEventId
    } finally { session.close(options: options) }
    require(wire.isClosed(), "closing the session left its stream lease unretired")
    require(!pool.isClosed(), "closing the session closed the shared pool")

    /* A second logical stream resumes from the committed cursor; the session must
     * be able to read, then end, on that same connection. */
    let resumed = pool.openRequest(base + "/events", "GET",
        regular: SseHttp2Session.resumeFields(lastEventId: committed), endStreamOnHeaders: true,
        options: options)
    let second = SseHttp2Session.attach(resumed, readBufferBytes: SSE_READ_BUFFER_BYTES,
        lastEventId: committed, options: options)
    var resumedCursor = sseCursor(committed, "resume")
    try {
        for (_ in 0..2) { resumedCursor = expectEvent(second, resumedCursor, "resumed") }
    } finally { second.close(options: options) }
    require(resumed.isClosed(), "the resumed stream lease survived its session")
    require(!pool.isClosed(), "the resumed session closed the shared pool")
    qualifyNoContent(pool, base, options)
}

private func qualifyNoContent(pool: Http2Client, base: String, options: IOOptions): Unit {
    let wire = pool.openRequest(base + "/no-content", "GET", regular: SseHttp2Session.resumeFields(),
        endStreamOnHeaders: true, options: options)
    let empty = SseHttp2Session.attach(wire, options: options)
    try {
        require(empty.nextEvent().isNone() && empty.status == 204, "204 did not produce normal EOF")
        require(wire.isClosed() && pool.observationSnapshot().streamLeases == 0, "204 retained a pool lease")
    } finally { empty.close(options: options) }
    let tail = pool.openRequest(base + "/after-204", "GET", endStreamOnHeaders: true, options: options)
    try { require(drainSibling(tail, options) == "ok", "204 did not leave a reusable connection") }
    finally { tail.close(options: options) }
}

main(args: Array<String>): Int64 {
    if (args.size != 1) { return 2 }
    if (args[0] == "server" || args[0] == "server-reset") {
        let reset = args[0] == "server-reset"
        spawnScoped({ => serveSse(reset) }).await()
        return 0
    }
    var port: Int64 = 0
    for (byte in args[0].toArray()) {
        if (byte < 48u8 || byte > 57u8) { return 2 }
        port = port * 10 + Int64(byte) - 48
        if (port > 65535) { return 2 }
    }
    if (port == 0) { return 2 }
    let base = "http://127.0.0.1:${port}"
    spawnScoped {
        let streams = LinuxStreamEngine()
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                let pool = Http2Client(HttpRoute(HttpCleartextAssembly(net)),
                    policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1))
                try {
                    let options = IOOptions(deadline: Some(net.clock.now() + 20 * Duration.second))
                    qualify(pool, base, options)
                    require(pool.observationSnapshot().reusable == 1,
                        "the exchange did not stay on one reusable connection")
                    require(pool.observationSnapshot().streamLeases == 0,
                        "a stream lease outlived its session")
                } finally { pool.close(options: IOOptions()) }
                if (!pool.isClosed()) { throw IllegalStateException("h2 sse interop: pool owner still live") }
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
    }.await()
    println("PASS h2c sse bounded stream, sibling on one connection, resumed cursor")
    0
}
