package oros.http

import oros.bytes.ByteView
import oros.http.h2.Http2DataClaim
import oros.io.{IOErrorKind, IOException}

private class Http2ReceivedChunk {
    Http2ReceivedChunk(let bytes: ByteView, let claim: ?Http2DataClaim) {}
    var next: ?Http2ReceivedChunk = None
    var offset: Int64 = 0
}

/** One stream's unread body, owned under that stream's gate. Network flow
 * credit may return a prefix immediately; each allocated frame is retained
 * until its last unread byte is delivered or discarded. No payload is copied
 * from the decoder into this queue. */
class Http2ReceivedBody {
    private static let SegmentLimit: Int64 = 256
    private var first: ?Http2ReceivedChunk = None
    private var last: ?Http2ReceivedChunk = None
    private var segments: Int64 = 0
    private var unread: Int64 = 0

    prop length: Int64 { get() { unread } }
    prop isEmpty: Bool { get() { unread == 0 } }

    // Ownership moves only on success. A padding-only frame owns no segment.
    func append(bytes: ByteView, claim: ?Http2DataClaim): Unit {
        if (bytes.size == 0) {
            if (let Some(lease) <- claim) { lease.release() }
            return
        }
        if (segments == SegmentLimit) { throw IOException(IOErrorKind.LimitExceeded, "HTTP/2 body segment limit") }
        let chunk = Http2ReceivedChunk(bytes, claim)
        if (let Some(tail) <- last) { tail.next = Some(chunk) } else { first = Some(chunk) }
        last = Some(chunk)
        segments++
        unread += bytes.size
    }

    func consume(destination: Array<Byte>, count: Int64): Unit {
        var delivered: Int64 = 0
        while (delivered < count) {
            let chunk = first.getOrThrow()
            let take = min(count - delivered, chunk.bytes.size - chunk.offset)
            chunk.bytes.slice(chunk.offset, take).copyTo(destination, destinationOffset: delivered)
            chunk.offset += take
            delivered += take
            unread -= take
            if (chunk.offset == chunk.bytes.size) { releaseFirst(chunk) }
        }
    }

    func clear(): Unit {
        unread = 0
        while (let Some(chunk) <- first) { releaseFirst(chunk) }
    }

    private func releaseFirst(chunk: Http2ReceivedChunk): Unit {
        first = chunk.next
        if (first.isNone()) { last = None }
        segments--
        if (let Some(lease) <- chunk.claim) { lease.release() }
    }
}
