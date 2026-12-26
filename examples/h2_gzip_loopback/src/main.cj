/*
 * Independent h2c consumer of the optional gzip response adapter.
 *
 * This example is the external-consumer side of the HTTP/2 gzip contract: it
 * uses only public `oros` API and one selected Linux network provider, and it
 * keeps exactly one TCP connection so that sibling independence is a real
 * HTTP/2 multiplexing fact rather than a second-socket coincidence.
 *
 * Peer contract implemented by `consumer/interop/h2_gzip_interop.py` (hyper-h2):
 *   /gzip-trailers  `content-encoding: gzip`, member bytes for "Oros-wire",
 *                   then trailing HEADERS carrying `x-final: done` after the
 *                   gzip DATA (a genuine post-body trailer block).
 *   /bad-crc        same member with a corrupted CRC trailer field.
 *   /identity       `x-seen-encoding` echoing the received `accept-encoding`,
 *                   `content-encoding: identity`, body "plain".
 *   /br             `content-encoding: br`, body "opaque".
 *   /sibling        `content-encoding: identity`, body "sibling".
 *
 * Expected peer markers: one TCP connection, `accept-encoding: gzip` on the
 * wrapper paths, an unchanged caller `accept-encoding: identity` on /identity,
 * and a post-body trailer block on /gzip-trailers.
 */

package oros_h2_gzip_loopback

import std.collection.ArrayList
import oros.concurrent.spawnScoped
import oros.http.{Http2Client, Http2PoolPolicy, Http2Stream, HttpCleartextAssembly, HttpRoute}
import oros.http.gzip.{GzipErrorCode, GzipException, GzipHttp2Policy, GzipHttp2Response}
import oros.io.IOOptions
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine

private func require(bool: Bool, what: String): Unit {
    if (!bool) { throw IllegalStateException("h2 gzip interop: ${what}") }
}

/* Pulls one response body to its end; a non-empty destination returning zero is
 * the real stream end, so a failure is never mistaken for EOF. */
private func drain(response: GzipHttp2Response, options: IOOptions): Array<Byte> {
    let output = ArrayList<Byte>()
    let buffer = Array<Byte>(4, repeat: 0u8)
    for (_ in 0..4096) {
        let count = response.read(buffer, options: options)
        if (count == 0) { return output.toArray() }
        require(count <= buffer.size && count > 0, "invalid body progress")
        for (index in 0..count) { output.add(buffer[index]) }
    }
    throw IllegalStateException("h2 gzip interop: body did not terminate")
}

/* Accumulates what the caller actually received before the failure. A failing
 * call claims only its own prefix, so earlier calls are joined here. */
private func failedPrefix(response: GzipHttp2Response, options: IOOptions): (GzipErrorCode, Array<Byte>) {
    var code = GzipErrorCode.Closed
    let received = ArrayList<Byte>()
    var seen = false
    for (_ in 0..4096) {
        let buffer = Array<Byte>(4, repeat: 0u8)
        try {
            let count = response.read(buffer, options: options)
            if (count == 0) {
                throw IllegalStateException("h2 gzip interop: corrupt member reported a verified EOF")
            }
            for (index in 0..count) { received.add(buffer[index]) }
        } catch (error: GzipException) {
            code = error.code
            for (index in 0..error.transferred) { received.add(buffer[index]) }
            seen = true
            break
        }
    }
    if (!seen) { throw IllegalStateException("h2 gzip interop: corrupt member was accepted") }
    (code, received.toArray())
}

private func qualify(pool: Http2Client, base: String, options: IOOptions): Unit {
    let strict = GzipHttp2Policy()
    /* Trailers stay invisible until the member trailer and stream end verify. */
    let trailers = strict.attach(pool.openRequest(base + "/gzip-trailers", "GET",
        regular: strict.requestFields(), endStreamOnHeaders: true, options: options), "GET", options: options)
    try {
        require(trailers.isDecoded, "/gzip-trailers must decode")
        require(!trailers.integrityVerified, "/gzip-trailers must not pre-claim integrity")
        require(trailers.trailers.isNone(), "unverified trailers leaked")
        require(!trailers.headers.contains("content-encoding"), "decoded view kept the coding")
        require(!trailers.headers.contains("content-length"), "decoded view kept the compressed length")
        require(trailers.headers.getFirst("x-mark") == Some("kept"), "decoded view dropped a normal field")
        require(trailers.wireHeaders.first("content-encoding") == Some("gzip"), "wire head lost the coding")
        require(String.fromUtf8(drain(trailers, options)) == "Oros-wire", "/gzip-trailers payload")
        require(trailers.integrityVerified, "/gzip-trailers must verify")
        require(trailers.decodedBytes == 9, "/gzip-trailers decoded count")
        require(trailers.memberCount == 1, "/gzip-trailers member count")
        let block = trailers.trailers.getOrThrow({ => IllegalStateException("verified trailers missing") })
        require(block.first("x-final") == Some("done"), "post-body trailer field lost")
    } finally { trailers.close(options: options) }

    /* One corrupted stream: precise delivered prefix, released stream, live sibling. */
    let corrupt = strict.attach(pool.openRequest(base + "/bad-crc", "GET",
        regular: strict.requestFields(), endStreamOnHeaders: true, options: options), "GET", options: options)
    let sibling = strict.attach(pool.openRequest(base + "/sibling", "GET",
        regular: strict.requestFields(), endStreamOnHeaders: true, options: options), "GET", options: options)
    try {
        let (code, prefix) = failedPrefix(corrupt, options)
        require(code == GzipErrorCode.ChecksumMismatch, "wrong gzip failure category: expected ChecksumMismatch")
        require(String.fromUtf8(prefix) == "Oros-wire", "corrupt prefix was not the plaintext prefix")
        require(!corrupt.integrityVerified, "corrupt member claimed integrity")
        require(corrupt.trailers.isNone(), "corrupt member exposed trailers")
        require(corrupt.isClosed(), "corrupt stream stayed live")
        require(corrupt.decodedBytes == 9, "corrupt decoded accounting")
        require(String.fromUtf8(drain(sibling, options)) == "sibling", "sibling did not complete on the same connection")
        /* A decoded sibling completes and verifies while the corrupt stream failed. */
        require(sibling.isDecoded && sibling.integrityVerified, "decoded sibling did not verify")
    } finally {
        corrupt.close(options: options)
        sibling.close(options: options)
    }

    /* A caller offer wins; `identity` is never rewritten to the gzip offer. */
    let callerOffered = strict.attach(pool.openRequest(base + "/identity", "GET",
        regular: [("accept-encoding", "identity")], endStreamOnHeaders: true, options: options), "GET", options: options)
    try {
        require(!callerOffered.isDecoded, "identity selected decoding")
        require(callerOffered.headers.getFirst("x-seen-encoding") == Some("identity"), "caller offer was rewritten")
        require(callerOffered.headers.getFirst("content-encoding") == Some("identity"), "raw view lost its coding")
        require(String.fromUtf8(drain(callerOffered, options)) == "plain", "/identity payload")
    } finally { callerOffered.close(options: options) }

    /* Unsupported coding fails closed and stays distinct from a raw pass-through. */
    let rejected = pool.openRequest(base + "/br", "GET",
        regular: strict.requestFields(), endStreamOnHeaders: true, options: options)
    var refused = false
    try { let _ = strict.attach(rejected, "GET", options: options) }
    catch (error: GzipException) { refused = error.code == GzipErrorCode.UnsupportedCoding }
    require(refused, "unsupported coding was not rejected")
    require(rejected.isClosed(), "rejected stream stayed live")

    let raw = GzipHttp2Policy(passThroughUnsupported: true)
    let passed = raw.attach(pool.openRequest(base + "/br", "GET",
        regular: raw.requestFields(), endStreamOnHeaders: true, options: options), "GET", options: options)
    try {
        require(!passed.isDecoded, "pass-through claimed decoding")
        require(passed.headers.getFirst("content-encoding") == Some("br"), "pass-through lost its coding")
        require(!passed.integrityVerified, "raw view claimed integrity")
        require(String.fromUtf8(drain(passed, options)) == "opaque", "pass-through payload")
    } finally { passed.close(options: options) }

    /* Everything above shared one connection and released every stream. */
    let snapshot = pool.observationSnapshot()
    require(snapshot.reusable == 1, "the exchange used more than one connection")
    require(snapshot.streamLeases == 0, "a stream lease outlived its response")
}

main(args: Array<String>): Int64 {
    if (args.size != 1) { return 2 }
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
                    let options = IOOptions(deadline: Some(net.clock.now() + 8 * Duration.second))
                    qualify(pool, base, options)
                } finally { pool.close() }
                if (!pool.isClosed()) { throw IllegalStateException("h2 gzip interop: pool owner still live") }
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
    }.await()
    println("PASS h2c gzip trailers, crc prefix, coding policy on one connection")
    0
}
