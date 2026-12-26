/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/server_connection.cj, Apache-2.0. Push reserves and
 * publishes through the existing connection, stream registry and writer. */
package oros.http

import oros.http.h2.{Http2StreamId, Http2StreamLimitException}
import oros.io.{DirectResource, DirectWriter, IOOptions}
import oros.time.Clock
import std.collection.ArrayList

/** One same-origin server-pushed response. It owns only the promised stream. */
public class Http2OutgoingPush <: DirectResource {
    private let connection: Http2Connection
    private let stream: Http2Stream

    init(connection: Http2Connection, stream: Http2Stream) { this.connection = connection; this.stream = stream }
    public prop id: Http2StreamId { get() { stream.id } }
    public prop clock: Clock { get() { stream.clock } }

    /** Lets the same writer publish the pushed response head. If ending on
     * the head, wait for its real write before reporting completion. */
    public func sendHead(status: Int64, fields!: Array<(String, String)> = [], endStream!: Bool = false,
        options!: IOOptions = IOOptions()): Unit {
        connection.sendResponseHead(stream, status, regular: fields, endStreamOnHeaders: endStream, options: options)
        if (endStream) { stream.endLocalStream(options: options) }
    }

    public func output(): DirectWriter { stream.output() }
    public func finish(options!: IOOptions = IOOptions()): Unit { stream.endLocalStream(options: options) }
    public func close(options!: IOOptions = IOOptions()): Unit { stream.close(options: options) }
    public func abort(): Unit { stream.abort() }
    public func isClosed(): Bool { stream.isClosed() }
}

/** Reserves one bodyless GET promise for a claimed client request. The URL
 * must have the same origin as that request. The peer and server must both
 * permit Push. No dispatch, response work or arbitrary callback is run here. */
public func pushHttp2(connection: Http2Connection, parent: Http2Stream, url: String,
    fields!: Array<(String, String)> = [], options!: IOOptions = IOOptions()): Http2OutgoingPush {
    options.checkActive(connection.clock)
    let origin = HttpOrigin.parse(url)
    let scheme = if (origin.isSecure) { "https" } else { "http" }
    if (fields.any({ field => http1ProxyOwnedHeader(field[0]) })) {
        throw IllegalArgumentException("HTTP/2 push request cannot carry proxy credentials")
    }
    let encoded = encodeHttp2RequestFields("GET", scheme, origin.authority, origin.requestTarget, fields)
    let length = try { parseContentLengths(http2OutgoingLengths(encoded)) }
        catch (failure: Http1FramingException) { throw IllegalArgumentException(failure.message) }
    if (let Some(count) <- length && count != 0) { throw IllegalArgumentException("HTTP/2 push request has a body") }
    connection.beginServerPush(parent, origin, encoded, options)
}

// All uses hold the connection gate; inspect a stream under its own gate.
// A queued irrevocable HPACK batch and an active DATA write still own slots.
class Http2LocalPushes {
    private let maxConcurrent: Int64
    private let streams = ArrayList<Http2Stream>()

    init(maxConcurrent: UInt32) { this.maxConcurrent = Int64(maxConcurrent) }

    func stage(stream: Http2Stream): Unit {
        var index = streams.size
        while (index > 0) {
            index--
            if (streams[index].canReleaseLocalPush()) { let _ = streams.remove(at: index) }
        }
        if (streams.size >= maxConcurrent) { throw Http2StreamLimitException("HTTP/2 server push capacity is exhausted") }
        streams.add(stream)
    }

    func retract(id: Http2StreamId): Unit {
        if (!streams.isEmpty() && streams[streams.size - 1].id.value == id.value) {
            let _ = streams.remove(at: streams.size - 1)
        }
    }

    func hasOutstanding(): Bool {
        for (stream in streams) {
            if (!stream.canReleaseLocalPush()) { return true }
        }
        false
    }
}

func requireServerPushOrigin(origin: HttpOrigin, parent: Http2RequestHead): Unit {
    let authority = if (parent.authority.isEmpty()) { parent.fields.first("host").getOrThrow() }
        else { parent.authority }
    let parentOrigin = HttpOrigin.parse("${parent.scheme}://${authority}/")
    if (!origin.sameOrigin(parentOrigin)) { throw IllegalArgumentException("HTTP/2 push must stay on the parent origin") }
}
