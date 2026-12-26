package oros.http

import oros.http.h2.{Http2ErrorCode, Http2ErrorScope, Http2ProtocolException, Http2StreamId}
import std.collection.ArrayList

/** Optional HTTP/2 client policy. A missing declaration is not a zero length
 * and does not limit streaming. Existing framing and DATA bounds still apply. */
public struct Http2ResponsePolicy {
    public let retainInformational: Bool
    public let maxDeclaredResponseBytes: ?Int64

    /** A negative declaration limit is invalid. Neither option is enabled by default. */
    public init(retainInformational!: Bool = false, maxDeclaredResponseBytes!: ?Int64 = None) {
        if (let Some(limit) <- maxDeclaredResponseBytes && limit < 0) {
            throw IllegalArgumentException("Negative declared response length limit")
        }
        this.retainInformational = retainInformational
        this.maxDeclaredResponseBytes = maxDeclaredResponseBytes
    }

    // Called after framing validation. HEAD and 304 have zero remaining body
    // bytes even when their representation length is nonzero. A tunnel has none.
    func admit(id: Http2StreamId, remaining: ?Int64): Unit {
        if (let Some(limit) <- maxDeclaredResponseBytes && let Some(length) <- remaining && length > limit) {
            throw Http2ProtocolException(Http2ErrorCode.Cancel, Http2ErrorScope.Stream(id),
                "Declared response length exceeds the configured limit")
        }
    }
}

/** A validated final or informational head. HTTP/2 has no reason phrase.
 * Headers exclude pseudo-fields. Declared length is not the number of body
 * bytes still to read; it is absent for a successful CONNECT. */
public struct HttpResponseHead {
    public let status: UInt16
    public let reason: ?String
    public let headers: HttpHeaders
    public let declaredContentLength: ?Int64

    init(head: Http1ResponseHead) {
        status = head.status
        reason = Some(head.reason)
        headers = head.headers
        declaredContentLength = parseContentLengths(head.headers.getAll("content-length"))
    }

    init(head: Http2ResponseHead, tunnel: Bool) {
        status = UInt16(head.status)
        reason = None
        headers = HttpHeaders(head.fields, regularStart: 1)
        declaredContentLength = if (tunnel) { None<Int64> } else { parseContentLengths(head.fields.all("content-length")) }
    }
}

/** One observation, not a live view. The caller owns the interim array.
 * None means informational fields were not retained, not that none arrived.
 * Trailers appear only after their own framing has been validated. */
public struct HttpResponseMetadata {
    public let head: HttpResponseHead
    public let informationalCount: Int64
    public let interim: ?Array<HttpResponseHead>
    public let trailer: ?HttpTrailer

    init(response: Http1Response) {
        head = HttpResponseHead(response.head)
        let prior = response.interim
        informationalCount = prior.size
        interim = Some(prior.map { value => HttpResponseHead(value) })
        trailer = response.body.trailer
    }

    init(finalHead: Http2ResponseHead, prior: ?ArrayList<Http2ResponseHead>, tail: ?Http2HeaderList,
        tunnel: Bool, retained: Bool) {
        head = HttpResponseHead(finalHead, tunnel)
        informationalCount = finalHead.informational
        interim = if (let Some(list) <- prior) {
            Some(Array<HttpResponseHead>(list.size, { i => HttpResponseHead(list[i], false) }))
        } else if (retained) { Some(Array<HttpResponseHead>()) } else { None<Array<HttpResponseHead>> }
        trailer = tail.map { fields => HttpTrailer(headers: HttpHeaders(fields, regularStart: 0)) }
    }
}
