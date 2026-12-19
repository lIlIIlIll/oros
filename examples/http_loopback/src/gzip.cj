package oros_http_loopback_example

import oros.bytes.{ByteBuffer, ByteView}
import oros.concurrent.CancellationSource
import oros.http.{HttpBufferBudget, HttpBufferLease, HttpClient, HttpHeadersBuilder}
import oros.http.sse.{SseLimits, SseSession, SseSessionPolicy}
import oros.http.gzip.{GzipClient, GzipException, GzipErrorCode, GzipLimits, GzipResponse}
import oros.io.{IOErrorKind, IOOptions, IOException}

private func pull(response: GzipResponse): String {
    let out = ByteBuffer(); let buffer = Array<Byte>(2, repeat: 0)
    while (true) {
        let n = response.read(buffer)
        if (n == 0) { break }
        out.append(ByteView(buffer).slice(0, n))
    }
    String.fromUtf8(out.toArray())
}

private func corruptPrefix(response: GzipResponse): String {
    let prefix = ByteBuffer(); let buffer = Array<Byte>(2, repeat: 0)
    while (true) {
        let count = try { response.read(buffer) } catch (e: GzipException) {
            requireFixture("checksum progress", e.code == GzipErrorCode.ChecksumMismatch && e.transferred == 1 && buffer[0] == b'e')
            prefix.append(ByteView(buffer).slice(0, e.transferred))
            return String.fromUtf8(prefix.toArray())
        }
        requireFixture("premature verified EOF", count > 0)
        prefix.append(ByteView(buffer).slice(0, count))
    }
    throw IllegalStateException("unreachable")
}

private func requireGzipMemberPayload(response: GzipResponse, expected: String): Unit {
    let buffer = Array<Byte>(2, repeat: 0)
    let body = ByteBuffer()
    for (_ in 0..(expected.size / buffer.size)) {
        requireFixture("two bytes per bounded read", response.read(buffer) == 2)
        body.append(ByteView(buffer))
    }
    requireFixture("exact member plaintext", String.fromUtf8(body.toArray()) == expected)
}

private func qualifyGzipMemberLimits(client: HttpClient, base: String, options: IOOptions): Unit {
    let get = clientRequest("GET")
    let rejected = GzipClient(client).request(base + "/members-default", get, options: options)
    try {
        requireGzipMemberPayload(rejected, "hello gzip")
        let buffer = Array<Byte>(2, repeat: 0x7f)
        let limited = try { let _ = rejected.read(buffer); false } catch (error: GzipException) {
            error.code == GzipErrorCode.MemberLimit && error.transferred == 0
        }
        requireFixture("default gzip member limit", limited && buffer == [0x7fu8, 0x7fu8] &&
            rejected.decodedBytes == 10 && rejected.memberCount == 1 && !rejected.integrityVerified)
        let retired = client.observationSnapshot()
        requireFixture("member rejection retired lease before close", retired.leasedConnections == 0 &&
            retired.idleConnections == 0 && retired.drainingConnections == 0)
    } finally { rejected.close() }

    let limits = GzipLimits(maximumMembers: 2, maximumEncodedBytes: 60, maximumDecodedBytes: 20, maximumReadBytes: 3)
    let accepted = GzipClient(client, limits: limits).request(base + "/members-exact", get, options: options)
    try {
        requireGzipMemberPayload(accepted, "hello gziphello gzip")
        requireFixture("last plaintext is not verified EOF", !accepted.integrityVerified &&
            client.observationSnapshot().leasedConnections == 1)
        requireFixture("exact encoded and decoded caps allow verified EOF", accepted.read(Array<Byte>(1, repeat: 0)) == 0 &&
            accepted.memberCount == 2 && accepted.encodedBytesRead == 60 && accepted.decodedBytes == 20 &&
            accepted.integrityVerified)
        let released = client.observationSnapshot()
        requireFixture("verified EOF returns a reusable connection",
            released.leasedConnections == 0 && released.idleConnections == 1)
    } finally { accepted.close() }
    println("PASS http-gzip-members default=MemberLimit:10 exact=2:60:20 verified-eof=1")
}

private func checkSseCompetition(client: HttpClient, base: String, budget: HttpBufferBudget, options: IOOptions): Unit {
    let small = SseLimits(maximumLineBytes: 64, maximumEventBytes: 128, maximumIdBytes: 16)
    let competing = SseSession.eventSource(client, base + "/not-sent", limits: small,
        policy: SseSessionPolicy(budget), readBufferBytes: 128, options: options)
    let busy = try { let _ = competing.receive(); false }
        catch (error: IOException) { error.kind == IOErrorKind.Busy && error.transferred == 0 }
        finally { competing.close() }
    requireFixture("SSE bypassed the active gzip charge", busy && budget.snapshot().waiting == 0)
}

func qualifyGzip(client: HttpClient, base: String, options: IOOptions, counters: Counters): Unit {
    let limits = GzipLimits(maximumMembers: 2)
    let budget = HttpBufferBudget(limits.maximumRetainedBytes)
    let auto = GzipClient(client, limits: limits, buffers: Some(budget))
    let get = clientRequest("GET")
    let plain = client.request(base + "/raw", get, options: options)
    let compressed = readAll(plain.body, options)
    requireFixture("raw bytes", compressed.size > 20 && compressed[0] == 0x1f && compressed[1] == 0x8b)
    plain.release(options: options)
    for (path in ["/fixed", "/chunked"]) {
        let response = auto.request(base + path, get, options: options)
        try {
            requireFixture("unverified prefix", response.isDecoded && !response.integrityVerified && response.trailer.isNone())
            requireFixture("gzip charge", budget.snapshot().reservedBytes == limits.maximumRetainedBytes)
            checkSseCompetition(client, base, budget, options)
            for (key in ["content-encoding", "content-md5", "content-digest", "digest", "etag"]) {
                requireFixture(key, response.wireHeaders.contains(key) && !response.headers.contains(key))
            }
            let framing = if (path == "/fixed") { "content-length" } else { "transfer-encoding" }
            requireFixture(framing, response.wireHeaders.contains(framing) && !response.headers.contains(framing))
            requireFixture("length planes", response.contentLength.isNone() && (path != "/fixed" || response.wireContentLength == Some(compressed.size)))
            requireFixture("payload", pull(response) == "Oros-wire" && response.decodedBytes == 9 &&
                response.encodedBytesRead == compressed.size && response.memberCount == 2 && response.integrityVerified)
            requireFixture("verified EOF retained content bytes", budget.snapshot().reservedBytes == 0u64)
            requireFixture("representation independent header", response.headers.getFirst("x-seen") == Some("yes"))
            if (path == "/chunked") { requireFixture("framing trailer", response.trailer.getOrThrow().headers.getFirst("x-final") == Some("done")) }
        } finally { response.close() }
    }
    let custom = auto.request(base + "/identity", clientRequest("GET", headers: HttpHeadersBuilder().add("aCcEpT-EnCoDiNg", "identity").build()), options: options)
    try {
        requireFixture("raw charge", budget.snapshot().reservedBytes == 0u64)
        requireFixture("identity", !custom.isDecoded && pull(custom) == "plain")
    } finally { custom.close() }
    for ((method, path) in [("HEAD", "/head"), ("GET", "/empty")]) {
        let held = if (method == "HEAD") { Some(budget.reserve(limits.maximumRetainedBytes, client.clock)) }
            else { None<HttpBufferLease> }
        let noBody = try { auto.request(base + path, clientRequest(method), options: options) }
            finally { if (let Some(lease) <- held) { lease.close() } }
        try { requireFixture("bodyless", !noBody.isDecoded && pull(noBody).isEmpty()) } finally { noBody.close() }
    }
    requireFixture("one reused socket", counters.connects.load() == 1)
    qualifyGzipMemberLimits(client, base, options)
    for (path in ["/unknown", "/duplicate", "/layered"]) {
        var rejected = false
        try { let _ = auto.request(base + path, get, options: options) }
        catch (e: GzipException) { rejected = e.code == GzipErrorCode.UnsupportedCoding }
        requireFixture("coding rejection", rejected && budget.snapshot().reservedBytes == 0u64)
    }
    let passed = GzipClient(client, passThroughUnsupported: true).request(base + "/pass", get, options: options)
    try { requireFixture("explicit raw", !passed.isDecoded && passed.headers.contains("content-encoding") && pull(passed) == "opaque") }
    finally { passed.close() }
    for (path in ["/bad-crc", "/truncated"]) {
        let corrupt = auto.request(base + path, get, options: options)
        var failed = false
        try {
            if (path == "/bad-crc") { failed = corruptPrefix(corrupt) == "Oros-wire" && corrupt.decodedBytes == 9 }
            else { let _ = pull(corrupt) }
        } catch (e: IOException) { failed = path == "/truncated" && e.kind == IOErrorKind.UnexpectedEof }
        finally { corrupt.close() }
        requireFixture("integrity boundary", failed && !corrupt.integrityVerified && corrupt.trailer.isNone())
        requireFixture("gzip failure retained bytes", budget.snapshot().reservedBytes == 0u64)
    }
    let stop = CancellationSource()
    let pending = auto.request(base + "/cancel", get, options: IOOptions(token: stop.token, deadline: options.deadline))
    try {
        let one = Array<Byte>(1, repeat: 0)
        requireFixture("cancel after consuming prefix", pending.read(one) == 1 && one[0] == b'O')
        stop.cancel()
        let cancelled = try { let _ = pending.read(one); false }
            catch (e: IOException) { e.kind == IOErrorKind.Cancelled && e.transferred == 0 }
        requireFixture("request stop applies to buffered plaintext", cancelled && pending.decodedBytes == 1 && !pending.integrityVerified)
    } finally { pending.close() }
    let abandoned = auto.request(base + "/abandon", get, options: options)
    let first = Array<Byte>(1, repeat: 0)
    requireFixture("codec still active after HTTP read-ahead", abandoned.read(first) == 1 && first[0] == 0x4f &&
        abandoned.wireContentLength == Some(abandoned.encodedBytesRead) && !abandoned.integrityVerified)
    abandoned.close(); abandoned.close()
    let before = counters.connects.load()
    let after = auto.request(base + "/next", get, options: options)
    try { requireFixture("new socket after abandon", counters.connects.load() == before + 1 && pull(after) == "next") }
    finally { after.close() }
    println("PASS http-gzip decoded=2 raw=2 bodyless=2 unsupported=3 corrupt=2 abandon=1")
}
