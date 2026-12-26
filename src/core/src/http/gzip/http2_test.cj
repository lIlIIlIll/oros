/*
 * HTTP/2 gzip ingress/body policy regressions.
 *
 * Reference: Wirestack `d496a242fec98cc3271f8f71b5a79a3aba60feea`,
 * `src/gzip/client.cj` and `src/gzip/native_test.cj`
 * (`rawClientDoesNotNegotiateOrDecodeAndWrapperRetainsWireMetadata`,
 * `unsupportedCodingFailsClosedUnlessExplicitRawPassThrough`,
 * `http2GzipCloseAndMalformedMemberLeaveActiveSiblingAlive`), Apache-2.0.
 *
 * Changed for Oros: the fixture is a real client and a real server
 * `Http2Connection` over two `pipeDirect` duplexes, because `oros.http.h2` is an
 * `internal package` and this sibling package can only use the public
 * `oros.http` API. Each connection still owns its reader and writer tasks: this
 * fixture starts them, awaits readiness and aborts them, exactly as a consumer
 * does. The gzip adapter only wraps `Http2Stream`, so no second protocol engine
 * or transport participates.
 *
 * Fixture boundary: no public API sends trailing HEADERS, so the verified-only
 * trailer projection is implemented but not exercised here; the cases below
 * cover the decoded view, integrity failure, coding policy, cancellation/early
 * close and cross-stream independence only.
 */

package oros.http.gzip

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.http.{Http2Connection, Http2Stream, HttpAdmissionGroup, HttpBufferBudget, HttpDuplex}
@When[test]
import oros.io.{DirectPipeReader, DirectPipeWriter, DirectResource, IOErrorKind, IOException, IOOptions, pipeDirect}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.collection.ArrayList
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* Wire fixtures verified against CPython `zlib` before being committed; the
 * tests themselves never call it. `gzipFixtureFixed` decodes to "hello gzip". */
@When[test]
private let gzipHttp2Fixture: String = "1f8b08000000000000ffcb48cdc9c95748afca2c0000196ad2df0a000000"

@When[test]
private func gzipHttp2Bytes(hex: String): Array<Byte> {
    let text = hex.toArray()
    let result = Array<Byte>(text.size / 2, repeat: 0u8)
    for (index in 0..result.size) {
        let high = gzipHttp2Nibble(text[index * 2])
        let low = gzipHttp2Nibble(text[index * 2 + 1])
        result[index] = (high << 4) | low
    }
    result
}

@When[test]
private func gzipHttp2Nibble(value: Byte): Byte {
    if (value <= 57u8) { value - 48u8 } else { value - 97u8 + 10u8 }
}

/* One member whose payload CRC no longer matches the trailer. */
@When[test]
private func gzipHttp2CorruptMember(): Array<Byte> {
    let bytes = gzipHttp2Bytes(gzipHttp2Fixture)
    bytes[bytes.size - 8] = bytes[bytes.size - 8] ^ 0x01u8
    bytes
}

/* Closes the one pipe direction feeding this connection's reader, which is what
 * a terminated transport looks like to the reader task. */
@When[test]
private class GzipHttp2Terminal <: DirectResource {
    private let inbound: DirectPipeWriter
    private let clockValue: Clock = SystemClock()

    init(inbound: DirectPipeWriter) { this.inbound = inbound }

    public prop clock: Clock { get() { clockValue } }

    public func close(options!: IOOptions): Unit {
        try { inbound.close(options: options) } catch (_: Exception) {} catch (_: Error) {}
    }

    public func abort(): Unit {
        try { inbound.abort() } catch (_: Exception) {} catch (_: Error) {}
    }

    public func isClosed(): Bool { inbound.isClosed() }
}

/*
 * A real client and server HTTP/2 connection over in-memory duplexes.
 *
 * `handler` answers each request the server accepts; returning without
 * `endLocalStream` leaves that peer stream open, which is how a stalled response
 * is produced. Teardown aborts both connections and every pipe direction, then
 * waits for the per-request tasks to leave the accept loop.
 */
@When[test]
private class GzipHttp2Harness {
    let client: Http2Connection
    let server: Http2Connection
    private let clientIn: DirectPipeReader
    private let clientOut: DirectPipeWriter
    private let serverIn: DirectPipeReader
    private let serverOut: DirectPipeWriter
    private let handler: (Http2Connection, Http2Stream) -> Unit

    init(handler: (Http2Connection, Http2Stream) -> Unit) {
        this.handler = handler
        let (serverSideReader, clientSideWriter) = pipeDirect(65536)
        let (clientSideReader, serverSideWriter) = pipeDirect(65536)
        serverIn = serverSideReader
        clientOut = clientSideWriter
        clientIn = clientSideReader
        serverOut = serverSideWriter
        client = Http2Connection.client(HttpDuplex(clientSideReader, clientSideWriter,
            GzipHttp2Terminal(serverSideWriter)))
        server = Http2Connection.server(HttpDuplex(serverSideReader, serverSideWriter,
            GzipHttp2Terminal(clientSideWriter)))
    }

    func run<T>(body: () -> T): T {
        spawnScoped {
            client.start()
            server.start()
            client.awaitReady()
            server.awaitReady()
            let serving = spawnScoped { serve() }
            var result: Option<T> = None
            var failure: Option<Exception> = None
            try {
                try { result = Some(body()) } catch (error: Exception) { failure = Some(error) }
            } finally { teardown() }
            try { serving.await() } catch (_: Exception) {} catch (_: Error) {}
            match (failure) { case Some(error) => throw error; case None => () }
            match (result) { case Some(value) => value; case None => throw IllegalStateException("no scenario result") }
        }.await()
    }

    private func serve(): Unit {
        while (true) {
            let stream = try { server.acceptRequest() }
                catch (_: IOException) { return }
                catch (_: IllegalStateException) { return }
            handler(server, stream)
        }
    }

    private func teardown(): Unit {
        client.abort()
        server.abort()
        gzipHttp2Quiet({ => clientIn.abort() })
        gzipHttp2Quiet({ => clientOut.abort() })
        gzipHttp2Quiet({ => serverIn.abort() })
        gzipHttp2Quiet({ => serverOut.abort() })
    }
}

@When[test]
private func gzipHttp2Quiet(action: () -> Unit): Unit {
    try { action() } catch (_: Exception) {} catch (_: Error) {}
}

/* Reads until the decoder reports a verified end or fails. */
@When[test]
private func gzipHttp2Drain(response: GzipHttp2Response, width!: Int64 = 4): ArrayList<Byte> {
    let output = ArrayList<Byte>()
    let buffer = Array<Byte>(width, repeat: 0u8)
    for (_ in 0..4096) {
        let count = response.read(buffer)
        if (count == 0) { return output }
        for (index in 0..count) { output.add(buffer[index]) }
    }
    throw IllegalStateException("gzip HTTP/2 body did not terminate")
}

@When[test]
private func gzipHttp2ServeBody(connection: Http2Connection, stream: Http2Stream,
    status: Int64, fields: Array<(String, String)>, body: Array<Byte>, endStream!: Bool = true): Unit {
    connection.sendResponseHead(stream, status, regular: fields)
    if (!body.isEmpty()) {
        let written = stream.output().write(ByteView(body), options: IOOptions())
        if (written != body.size) { throw IllegalStateException("partial HTTP/2 response body write") }
    }
    if (endStream) { stream.endLocalStream() }
}

@When[test]
private func gzipHttp2ServeHeadOnly(connection: Http2Connection, stream: Http2Stream,
    fields: Array<(String, String)>): Unit {
    connection.sendResponseHead(stream, 200, regular: fields)
}

@Test
class GzipHttp2PolicyTest {
    @TestCase
    func requestOfferKeepsCallerCodingAndAddsLowercaseGzipOnlyWhenAbsent(): Unit {
        let policy = GzipHttp2Policy()
        let absent = policy.requestFields(existing: [("x-a", "1")])
        @Expect(absent.size, 2)
        @Expect(absent[0][0], "x-a")
        @Expect(absent[1][0], "accept-encoding")
        @Expect(absent[1][1], "gzip")
        let supplied = policy.requestFields(existing: [("Accept-Encoding", "identity"), ("x-b", "2")])
        @Expect(supplied.size, 2)
        @Expect(supplied[0][0], "Accept-Encoding")
        @Expect(supplied[0][1], "identity")
        let bridged = policy.requestFields(existing: [("accept-encoding", "br")])
        @Expect(bridged.size, 1)
        @Expect(bridged[0][1], "br")
        @Expect(policy.requestFields().size, 1)
    }

    @TestCase
    func rejectedContentChargeRetiresOnlyTheAttachedStream(): Unit {
        let member = gzipHttp2Bytes(gzipHttp2Fixture)
        let harness = GzipHttp2Harness({ connection, stream =>
            gzipHttp2ServeBody(connection, stream, 200, [("content-encoding", "gzip")], member)
        })
        harness.run {
            let bytes = GzipLimits().maximumRetainedBytes
            let budget = HttpBufferBudget(bytes)
            let policy = GzipHttp2Policy(buffers: Some(budget))
            let held = policy.attach(harness.client.openRequest("GET", "http", "origin.test", "/held",
                endStreamOnHeaders: true), "GET")
            let other = harness.client.openRequest("GET", "http", "origin.test", "/other", endStreamOnHeaders: true)
            let failure = @AssertThrows[IOException](policy.attach(other, "GET"))
            @Expect(failure.kind == IOErrorKind.Busy && failure.transferred == 0 && other.isClosed())
            @Expect(budget.snapshot().reservedBytes, bytes)
            @Expect(String.fromUtf8(gzipHttp2Drain(held).toArray()), "hello gzip")
            @Expect(budget.snapshot().reservedBytes == 0u64 && harness.client.isRunning)
            held.close()
        }
    }

    @TestCase
    func groupedBudgetRejectsGzipOnAnOpenHttp2StreamWithoutWaiting(): Unit {
        let member = gzipHttp2Bytes(gzipHttp2Fixture)
        let harness = GzipHttp2Harness({ connection, stream =>
            gzipHttp2ServeBody(connection, stream, 200, [("content-encoding", "gzip")], member)
        })
        harness.run {
            let bytes = GzipLimits().maximumRetainedBytes
            let group = HttpAdmissionGroup(1)
            let budget = HttpBufferBudget(group, bytes, maximumWaiters: 1)
            let held = budget.reserve(bytes, SystemClock())
            let policy = GzipHttp2Policy(buffers: Some(budget))
            let stream = harness.client.openRequest("GET", "http", "origin.test", "/blocked",
                regular: policy.requestFields(), endStreamOnHeaders: true)
            let _ = stream.awaitResponse()
            let options = IOOptions(deadline: Some(stream.clock.now() + Duration.second))
            try {
                let failure = @AssertThrows[IOException](policy.attach(stream, "GET", options: options))
                @Expect(failure.kind == IOErrorKind.Busy && failure.transferred == 0)
                @Expect(stream.isClosed())
                @Expect(budget.snapshot().waiting == 0 && group.snapshot().waiting == 0)
                @Expect(budget.snapshot().reservedBytes == bytes)
            } finally { held.close(); budget.close() }
        }
    }

    @TestCase
    func decodedResponseKeepsWireHeadAndOmitsEncodedRepresentationFields(): Unit {
        let member = gzipHttp2Bytes(gzipHttp2Fixture)
        let harness = GzipHttp2Harness({ connection, stream =>
            gzipHttp2ServeBody(connection, stream, 200, [
                ("content-encoding", "gzip"),
                ("content-length", member.size.toString()),
                ("etag", "\"v1\""),
                ("x-kept", "yes")
            ], member)
        })
        harness.run {
            let policy = GzipHttp2Policy()
            let stream = harness.client.openRequest("GET", "http", "origin.test", "/fixed",
                regular: policy.requestFields(), endStreamOnHeaders: true)
            let response = policy.attach(stream, "GET")
            @Expect(response.status, 200)
            @Expect(response.isDecoded)
            @Expect(response.headers.getFirst("x-kept"), Some("yes"))
            @Expect(!response.headers.contains("content-encoding"))
            @Expect(!response.headers.contains("content-length"))
            @Expect(!response.headers.contains("etag"))
            @Expect(response.wireHeaders.first("etag"), Some("\"v1\""))
            @Expect(response.wireHeaders.first("content-encoding"), Some("gzip"))
            @Expect(response.wireContentLength, Some(member.size))
            @Expect(response.contentLength.isNone())
            @Expect(!response.integrityVerified)
            @Expect(String.fromUtf8(gzipHttp2Drain(response).toArray()), "hello gzip")
            @Expect(response.decodedBytes, 10)
            @Expect(response.encodedBytesRead, member.size)
            @Expect(response.memberCount, 1)
            @Expect(response.integrityVerified)
            @Expect(response.isClosed())
            @Expect(gzipHttp2Drain(response).toArray().isEmpty())
        }
    }

    @TestCase
    func corruptTrailerReportsThePlaintextPrefixAndLeavesTheSiblingStreamAlive(): Unit {
        let member = gzipHttp2Bytes(gzipHttp2Fixture)
        let harness = GzipHttp2Harness({ connection, stream =>
            let coding = if (stream.awaitRequest().path == "/broken") { gzipHttp2CorruptMember() } else { member }
            gzipHttp2ServeBody(connection, stream, 200, [
                ("content-encoding", "gzip"),
                ("content-length", coding.size.toString())
            ], coding)
        })
        harness.run {
            let policy = GzipHttp2Policy()
            let broken = policy.attach(harness.client.openRequest("GET", "http", "origin.test", "/broken",
                regular: policy.requestFields(), endStreamOnHeaders: true), "GET")
            let buffer = Array<Byte>(4, repeat: 0u8)
            @Expect(broken.read(buffer), 4)
            @Expect(broken.read(buffer), 4)
            var code: ?GzipErrorCode = None<GzipErrorCode>
            var transferred: Int64 = -1
            try {
                let _ = broken.read(buffer)
            } catch (error: GzipException) {
                code = Some(error.code)
                transferred = error.transferred
            }
            @Expect(code, Some(GzipErrorCode.ChecksumMismatch))
            @Expect(transferred, 2)
            @Expect(buffer[0], b'i')
            @Expect(buffer[1], b'p')
            @Expect(broken.decodedBytes, 10)
            @Expect(!broken.integrityVerified)
            @Expect(broken.isClosed())
            @Expect(harness.client.isRunning)

            let sibling = policy.attach(harness.client.openRequest("GET", "http", "origin.test", "/sibling",
                regular: policy.requestFields(), endStreamOnHeaders: true), "GET")
            @Expect(String.fromUtf8(gzipHttp2Drain(sibling).toArray()), "hello gzip")
            @Expect(sibling.isDecoded)
            @Expect(sibling.integrityVerified)
            @Expect(sibling.decodedBytes, 10)
            @Expect(sibling.encodedBytesRead, member.size)
        }
    }

    @TestCase
    func unknownCodingFailsClosedUnlessRawPassThroughIsSelected(): Unit {
        let harness = GzipHttp2Harness({ connection, stream =>
            let fields = [("content-encoding", "br"), ("content-length", "6"), ("etag", "\"e\"")]
            if (stream.awaitRequest().path == "/strict") {
                // Rejection is decided by HEADERS. A successful DATA write would
                // race the expected RST and could stop this fixture's accept loop.
                gzipHttp2ServeHeadOnly(connection, stream, fields)
            } else {
                gzipHttp2ServeBody(connection, stream, 200, fields, "opaque".toArray())
            }
        })
        harness.run {
            let strict = GzipHttp2Policy()
            let rejected = harness.client.openRequest("GET", "http", "origin.test", "/strict",
                regular: strict.requestFields(), endStreamOnHeaders: true)
            var coding: ?GzipErrorCode = None<GzipErrorCode>
            try { let _ = strict.attach(rejected, "GET") } catch (error: GzipException) {
                coding = Some(error.code)
            }
            @Expect(coding, Some(GzipErrorCode.UnsupportedCoding))
            @Expect(rejected.isClosed())
            @Expect(harness.client.isRunning)

            let raw = GzipHttp2Policy(passThroughUnsupported: true)
            let passed = raw.attach(harness.client.openRequest("GET", "http", "origin.test", "/raw",
                regular: raw.requestFields(), endStreamOnHeaders: true), "GET")
            @Expect(!passed.isDecoded)
            @Expect(passed.headers.getFirst("content-encoding"), Some("br"))
            @Expect(passed.headers.getFirst("etag"), Some("\"e\""))
            @Expect(passed.contentLength, Some(6))
            @Expect(passed.wireContentLength, Some(6))
            @Expect(passed.integrityVerified, false)
            @Expect(String.fromUtf8(gzipHttp2Drain(passed, width: 2).toArray()), "opaque")
            @Expect(passed.isClosed())
        }
    }

    @TestCase
    func expiredReadAndEarlyCloseReleaseOnlyTheAffectedStream(): Unit {
        let member = gzipHttp2Bytes(gzipHttp2Fixture)
        let harness = GzipHttp2Harness({ connection, stream =>
            match (stream.awaitRequest().path) {
                case "/stall" => gzipHttp2ServeHeadOnly(connection, stream, [("content-encoding", "gzip")])
                case "/early" => gzipHttp2ServeHeadOnly(connection, stream, [("content-encoding", "gzip")])
                case _ => gzipHttp2ServeBody(connection, stream, 200, [("content-encoding", "gzip")], member)
            }
        })
        harness.run {
            let policy = GzipHttp2Policy()
            let deadline = IOOptions(deadline: Some(SystemClock().now() + 400 * Duration.millisecond))
            let stalled = policy.attach(harness.client.openRequest("GET", "http", "origin.test", "/stall",
                regular: policy.requestFields(), endStreamOnHeaders: true), "GET", options: deadline)
            var kind: Option<IOErrorKind> = None<IOErrorKind>
            try {
                let _ = stalled.read(Array<Byte>(4, repeat: 0u8), options: deadline)
            } catch (error: IOException) {
                kind = Some(error.kind)
            }
            @Expect(kind, Some(IOErrorKind.TimedOut))
            @Expect(stalled.isClosed())
            @Expect(harness.client.isRunning)

            let early = policy.attach(harness.client.openRequest("GET", "http", "origin.test", "/early",
                regular: policy.requestFields(), endStreamOnHeaders: true), "GET")
            @Expect(!early.integrityVerified)
            early.close()
            @Expect(early.isClosed())

            let live = policy.attach(harness.client.openRequest("GET", "http", "origin.test", "/live",
                regular: policy.requestFields(), endStreamOnHeaders: true), "GET")
            @Expect(String.fromUtf8(gzipHttp2Drain(live).toArray()), "hello gzip")
            @Expect(live.integrityVerified)
            @Expect(harness.client.isRunning)
        }
    }

    @TestCase
    func outputLimitReleasesOnlyItsHttp2StreamAndLeavesTheSiblingUsable(): Unit {
        let member = gzipHttp2Bytes(gzipHttp2Fixture)
        let harness = GzipHttp2Harness({ connection, stream =>
            // Let the decoder's reset own the limited stream's termination.
            let limited = stream.awaitRequest().path == "/limited"
            gzipHttp2ServeBody(connection, stream, 200, [("content-encoding", "gzip")], member, endStream: !limited)
        })
        harness.run {
            let limited = GzipHttp2Policy(limits: GzipLimits(maximumDecodedBytes: 4))
            let rejected = limited.attach(harness.client.openRequest("GET", "http", "origin.test", "/limited",
                regular: limited.requestFields(), endStreamOnHeaders: true), "GET")
            let error = @AssertThrows[GzipException](gzipHttp2Drain(rejected))
            @Expect(error.code, GzipErrorCode.OutputLimit)
            @Expect(rejected.isClosed())
            @Expect(harness.client.isRunning)

            let siblingPolicy = GzipHttp2Policy()
            let sibling = siblingPolicy.attach(harness.client.openRequest("GET", "http", "origin.test", "/sibling",
                regular: siblingPolicy.requestFields(), endStreamOnHeaders: true), "GET")
            @Expect(String.fromUtf8(gzipHttp2Drain(sibling).toArray()), "hello gzip")
            @Expect(sibling.integrityVerified)
            @Expect(harness.client.isRunning)
        }
    }

    @TestCase
    func truncatedMemberAtStreamEndIsAFailureNotAnEof(): Unit {
        let member = gzipHttp2Bytes(gzipHttp2Fixture)
        let truncated = member[0..(member.size - 6)]
        let harness = GzipHttp2Harness({ connection, stream =>
            gzipHttp2ServeBody(connection, stream, 200, [
                ("content-encoding", "gzip"),
                ("content-length", truncated.size.toString())
            ], truncated)
        })
        harness.run {
            let policy = GzipHttp2Policy()
            let response = policy.attach(harness.client.openRequest("GET", "http", "origin.test", "/truncated",
                regular: policy.requestFields(), endStreamOnHeaders: true), "GET")
            var code: ?GzipErrorCode = None<GzipErrorCode>
            var transferred: Int64 = -1
            var sawZero: Bool = false
            let buffer = Array<Byte>(4, repeat: 0u8)
            try {
                for (_ in 0..8) { if (response.read(buffer) == 0) { sawZero = true } }
            } catch (error: GzipException) {
                code = Some(error.code)
                transferred = error.transferred
            }
            @Expect(!sawZero)
            @Expect(code, Some(GzipErrorCode.UnexpectedEof))
            /* The failing call's two decoded bytes are its own claimed prefix. */
            @Expect(transferred, 2)
            @Expect(buffer[0], b'i')
            @Expect(buffer[1], b'p')
            @Expect(response.decodedBytes, 10)
            @Expect(!response.integrityVerified)
            @Expect(response.isClosed())
            @Expect(harness.client.isRunning)
        }
    }

    @TestCase
    func peerResetDuringARawBodyReleasesOnlyThatStream(): Unit {
        let harness = GzipHttp2Harness({ connection, stream =>
            match (stream.awaitRequest().path) {
                case "/reset" =>
                    // A committed head plus a peer reset: no body byte ever arrives.
                    connection.sendResponseHead(stream, 200, regular: [("content-encoding", "br")])
                    connection.resetStream(stream)
                case _ => gzipHttp2ServeBody(connection, stream, 200, [("x-plain", "1")], "still serving".toArray())
            }
        })
        harness.run {
            let raw = GzipHttp2Policy(passThroughUnsupported: true)
            let reset = raw.attach(harness.client.openRequest("GET", "http", "origin.test", "/reset",
                regular: raw.requestFields(), endStreamOnHeaders: true), "GET")
            var kind: Option<IOErrorKind> = None<IOErrorKind>
            try {
                let _ = reset.read(Array<Byte>(4, repeat: 0u8))
            } catch (error: IOException) {
                kind = Some(error.kind)
            }
            @Expect(kind, Some(IOErrorKind.BrokenPipe))
            @Expect(reset.isClosed())
            @Expect(harness.client.isRunning)

            let live = raw.attach(harness.client.openRequest("GET", "http", "origin.test", "/live",
                regular: raw.requestFields(), endStreamOnHeaders: true), "GET")
            @Expect(String.fromUtf8(gzipHttp2Drain(live).toArray()), "still serving")
            @Expect(live.headers.getFirst("x-plain"), Some("1"))
        }
    }

    @TestCase
    func bodylessExchangeSkipsTheCodingPolicyAndKeepsTheWireHead(): Unit {
        let harness = GzipHttp2Harness({ connection, stream =>
            let method = stream.awaitRequest().method
            if (method == "HEAD") {
                connection.sendResponseHead(stream, 200,
                    regular: [("content-encoding", "br"), ("x-head", "1")], endStreamOnHeaders: true)
            } else {
                connection.sendResponseHead(stream, 204,
                    regular: [("content-encoding", "br")], endStreamOnHeaders: true)
            }
        })
        harness.run {
            let policy = GzipHttp2Policy()
            for ((method, status) in [("HEAD", 200), ("GET", 204)]) {
                let response = policy.attach(harness.client.openRequest(method, "http", "origin.test", "/empty",
                    regular: policy.requestFields(), endStreamOnHeaders: true), method)
                @Expect(response.status, Int64(status))
                @Expect(!response.isDecoded)
                @Expect(response.headers.getFirst("content-encoding"), Some("br"))
                @Expect(response.read(Array<Byte>(4, repeat: 0u8)), 0)
                @Expect(response.encodedBytesRead, 0)
                @Expect(!response.integrityVerified)
            }
        }
    }
}
