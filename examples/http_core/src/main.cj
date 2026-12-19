package oros_http_core_example

import oros.bytes.{ByteView, compare}
import oros.concurrent.spawnScoped
import oros.http.{CookieJar, Http1PoolPolicy, Http2PoolPolicy, HttpAdmissionGroup, HttpBufferBudget, HttpOrigin,
    HttpRequestPolicy}
import oros.time.{SystemClock, UtcClock}
import std.time.DateTime
import oros.http.{Http1BodyReader, Http1MessageBody, Http1ResponseHeadParser, HttpMethod}
import oros.io.{DirectBytesReader, IOException, IOErrorKind, IOOptions}

private func sharedAdmission(): Bool {
    let group = HttpAdmissionGroup(1)
    let requests = HttpRequestPolicy()
    let h1 = Http1PoolPolicy(group, base: Http1PoolPolicy(requests))
    let h2 = Http2PoolPolicy(requests, base: Http2PoolPolicy(group))
    if (!refEq(h1.requests.getOrThrow(), requests) || !refEq(h2.requests.getOrThrow(), requests)) { return false }
    let budget = HttpBufferBudget(group, 8u64, maximumWaiters: 1)
    let clock = SystemClock()
    let held = budget.reserve(4u64, clock)
    try {
        group.seal()
        let unexpected = budget.reserve(1u64, clock)
        unexpected.close()
        return false
    } catch (failure: IOException) {
        if (failure.kind != IOErrorKind.Closed || failure.transferred != 0 ||
            budget.snapshot().reservedBytes != 4u64) { return false }
    } finally { held.close() }
    let snapshot = group.snapshot()
    snapshot.isSealed && snapshot.waiting == 0 && snapshot.highWaterWaiters == 0 &&
        budget.snapshot().reservedBytes == 0u64
}

private func snapshotSurvivesSourceReuse(): Bool {
    let buffer = "[abc]".toArray()
    let request = Http1MessageBody.snapshot(ByteView(buffer).slice(1, 3))
    buffer[1] = b'X'
    if (request.length != Some(3)) { return false }
    let target = Array<Byte>(3, repeat: 0)
    for (_ in 0..2) {
        let reader = request.open()
        if (reader.read(target, options: IOOptions()) != 3 || compare(ByteView(target), ByteView("abc")) != EQ ||
            reader.read(target, options: IOOptions()) != 0) { return false }
    }
    true
}

private class FixedUtc <: UtcClock {
    public func nowUTC(): DateTime {
        DateTime.ofUTC(year: 2021, month: 6, dayOfMonth: 9, hour: 10, minute: 18, second: 13)
    }
}

main(): Int64 {
    let origin = HttpOrigin.parse("https://example.test/")
    let jar = CookieJar(clock: FixedUtc())
    if (!jar.acceptSetCookie("k=v; Expires=Wed, 09 Jun 2021 10:18:14 GMT", origin) ||
        jar.headerFor(origin) != "k=v") { return 1 }
    let parser = Http1ResponseHeadParser(HttpMethod("GET"))
    if (parser.feed("HTTP/1.1 200 O".toArray()).isSome()) { return 1 }
    let response = parser.feed("K\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nab".toArray()).getOrThrow()
    let rest = DirectBytesReader(ByteView("c\r\n0\r\n\r\nNEXT"))
    let body = Http1BodyReader(response.head.framing, rest, prefetched: ByteView(response.remaining))
    let count = spawnScoped {
        let one = Array<Byte>(1, repeat: 0)
        for (b in "abc".toArray()) {
            if (body.read(one) != 1 || one[0] != b) { return -1 }
        }
        body.read(one)
    }.await()
    if (response.head.status != 200 || count != 0 || !body.isReusable || body.bodyBytesRead != 3 ||
        compare(body.messageRemainder, ByteView("NEXT")) != EQ) { return 1 }
    if (!snapshotSurvivesSourceReuse() || !sharedAdmission()) { return 1 }
    println("PASS http-core")
    return 0
}
