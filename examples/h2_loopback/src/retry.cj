package oros_h2_loopback

import oros.bytes.ByteView
import oros.http.{Http1ClientRequest, Http1MessageBody, Http2Client, Http2PoolPolicy, Http2Stream,
    HttpBodyOwnership, HttpMethod, HttpRetryPolicy, HttpRetrySafety}
import oros.io.{DirectMemoryStream, IOErrorKind, IOException, IOOptions, readExactDirect}
import std.env.getStdOut

func requireRetryBody(stream: Http2Stream, expected: String, options: IOOptions): Unit {
    try {
        let bytes = Array<Byte>(expected.size, repeat: 0)
        readExactDirect(stream.reader(), bytes, options: options)
        if (String.fromUtf8(bytes) != expected || stream.reader().read([0u8], options: options) != 0) {
            throw IllegalStateException("wrong final body from H2 retry")
        }
    } finally { stream.close(options: options) }
}

func checkH2Retry(pool: Http2Client, origin: String, mode: String, options: IOOptions): Unit {
    let sibling = pool.openRequest(origin + "/sibling", "POST", options: options)
    let opens = [0i64]
    let uploading = mode == "replay-body" || mode == "one-shot"
    let body = if (uploading) {
        Some(Http1MessageBody(Some(4), { =>
            opens[0]++
            DirectMemoryStream.fromBytes(ByteView("data"))
        }, ownership: if (mode == "one-shot") { HttpBodyOwnership.OneShot } else { HttpBodyOwnership.Replayable }))
    } else { None<Http1MessageBody> }
    let safety = if (uploading) { HttpRetrySafety.ExplicitlySafe } else { HttpRetrySafety.IdempotentMethods }
    let request = Http1ClientRequest(HttpMethod(if (uploading || mode == "post") { "POST" } else { "GET" }), body: body)
    let policy = if (mode == "disabled") { None<HttpRetryPolicy> } else { Some(HttpRetryPolicy(safety: safety)) }
    try {
        let attempt = { => pool.request(origin + "/retry", request, options: options, retry: policy) }
        if (mode == "excluded" || mode == "replay-body" || mode.startsWith("delivered")) {
            let response = attempt()
            if (mode.startsWith("delivered")) { verifyH2Handoff(response, mode, options) }
            else { requireRetryBody(response, "retry", options) }
        } else {
            let ended = try { let _ = attempt(); false } catch (error: IOException) { error.kind == IOErrorKind.BrokenPipe }
            if (!ended) { throw IllegalStateException("a failed H2 attempt was delivered") }
        }
        if (opens[0] != (if (mode == "replay-body") { 2 } else if (uploading) { 1 } else { 0 })) {
            throw IllegalStateException("the retry did not reopen exactly the permitted request body")
        }
        if (pool.observationSnapshot().streamLeases != 1) { throw IllegalStateException("failed stream lease leaked") }
        if (sibling.output().write(ByteView("sibling"), options: options) != 7) {
            throw IllegalStateException("retry disturbed an admitted sibling")
        }
        sibling.endLocalStream(options: options)
        requireRetryBody(sibling, "old", options)
    } finally { sibling.close(options: options) }
}

private func verifyH2Handoff(response: Http2Stream, mode: String, options: IOOptions): Unit {
    try {
        if (response.awaitResponse(options: options).status != 200) { throw IllegalStateException("wrong committed head") }
        if (mode == "delivered-goaway") {
            getStdOut().write("H2 FINAL HANDOFF\n".toArray())
            getStdOut().flush()
        }
        let ended = try { let _ = response.reader().read([0u8], options: options); false }
            catch (error: IOException) { error.kind == IOErrorKind.BrokenPipe }
        if (!ended) { throw IllegalStateException("handoff did not preserve the peer reset") }
        if (mode == "delivered-goaway") {
            let observed = response.goAwayEvidence.getOrThrow()
            if (observed.lastStreamId.value >= response.id.value || observed.definitelyNotProcessed) {
                throw IllegalStateException("contradictory GOAWAY overruled the committed response")
            }
        }
    } finally { response.close(options: options) }
}
