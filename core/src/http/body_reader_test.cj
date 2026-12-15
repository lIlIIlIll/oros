/*
 * Regression tests for the HTTP/1.1 streaming body reader.
 *
 * Fixtures are real `oros.io` sources: in-memory `DirectBytesReader` for
 * prefetched and pipelined bytes, a managed `DirectPipeReader` for buffered
 * data, cancellation and a truncated pipe, and small scripted readers for a
 * lower failure that carries a verified prefix. Every case asserts payload
 * bytes, payload progress, framing consumption and reusability, so a reader
 * that silently dropped, double-counted or leaked framing bytes cannot pass.
 */

package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{DirectBytesReader, DirectReader, IOFailureReason, IOErrorKind, IOException, IOOptions, pipeDirect}
@When[test]
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock}
@When[test]
import std.collection.ArrayList
@When[test]
import std.time.MonoTime
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private func expectBodyBytes(what: String, actual: Array<Byte>, expected: String): Unit {
    let text = String.fromUtf8(actual)
    if (text != expected) { throw IllegalStateException("${what}: \"${text}\" != \"${expected}\"") }
}

@When[test]
private func expectBodyCount(what: String, actual: Int64, expected: Int64): Unit {
    if (actual != expected) { throw IllegalStateException("${what}: ${actual} != ${expected}") }
}

@When[test]
private func expectBodyTrue(what: String, value: Bool): Unit {
    if (!value) { throw IllegalStateException(what) }
}

@When[test]
private func expectBodyFailure(kind: IOErrorKind, what: String, action: () -> Unit): IOException {
    try {
        action()
    } catch (error: IOException) {
        if (error.kind != kind) { throw IllegalStateException("${what}: kind ${error.kind} != ${kind}") }
        return error
    }
    throw IllegalStateException("${what}: no failure")
}

@When[test]
private func readBodyText(reader: DirectReader): String {
    let buffer = Array<Byte>(64, repeat: 0)
    let count = reader.read(buffer, options: IOOptions())
    String.fromUtf8(buffer.slice(0, count))
}

/*
 * A source that yields its prefix on the first read and then reports a real
 * failure carrying a verified prefix, exactly like a transport that wrote some
 * bytes before the error.
 */
@When[test]
private class FaultingReader <: DirectReader {
    private let prefix: Array<Byte>
    private let partial: Array<Byte>
    private let failureKind: IOErrorKind
    private let reason: ?IOFailureReason
    private var served = false
    private var thrown: Option<IOException> = None<IOException>

    init(prefix: String, partial: String, failureKind!: IOErrorKind = IOErrorKind.Faulted,
        reason!: ?IOFailureReason = None) {
        this.prefix = prefix.toArray()
        this.partial = partial.toArray()
        this.failureKind = failureKind
        this.reason = reason
    }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public prop lastFailure: ?IOException {
        get() { thrown }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (options.token.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
        if (!served) {
            served = true
            if (prefix.size > destination.size) {
                throw IllegalStateException("FaultingReader prefix must fit one request")
            }
            for (index in 0..prefix.size) { destination[index] = prefix[index] }
            if (prefix.size > 0) { return prefix.size }
        }
        let count = min(destination.size, partial.size)
        for (index in 0..count) { destination[index] = partial[index] }
        let error = if (let Some(code) <- reason) {
            IOException(failureKind, count, code, nativeStatus: 54)
        } else { IOException(failureKind, count, nativeStatus: 54) }
        thrown = Some(error)
        throw error
    }
}

/* A source that delivers its bytes and then reports a real EOF. */
@When[test]
private class ExhaustingReader <: DirectReader {
    private let data: Array<Byte>
    private var offset: Int64 = 0

    init(data: String) { this.data = data.toArray() }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (options.token.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
        let count = min(data.size - offset, destination.size)
        for (index in 0..count) { destination[index] = data[offset + index] }
        offset += count
        count
    }
}

@When[test]
@Test
class Http1BodyReaderTest {
    @TestCase
    func aDeclaredLengthAboveTheBodyLimitIsRejectedBeforeAnyRead(): Unit {
        spawnScoped {
            let source = DirectBytesReader(ByteView("abcdef"))
            var rejected = false
            try {
                let _ = Http1BodyReader(
                    Http1BodyFraming.ContentLength(6), source, limits: HttpLimits(maxBodyBytes: 4)
                )
            } catch (_: Http1FramingException) {
                rejected = true
            }
            expectBodyTrue("oversized declared length rejected", rejected)
            /* The source was not touched by the rejected construction. */
            let buffer = Array<Byte>(8, repeat: 0)
            expectBodyCount("source untouched", source.read(buffer, options: IOOptions()), 6)

            /* A streaming response keeps per-chunk bounds without a lifetime ceiling. */
            let streamed = Http1BodyReader(
                Http1BodyFraming.ContentLength(6), DirectBytesReader(ByteView.empty), prefetched: ByteView("abcdef"),
                limits: HttpLimits(maxBodyBytes: 4), streamingResponse: true
            )
            expectBodyCount("streaming declared length delivered",
                streamed.read(buffer, options: IOOptions()), 6)
            expectBodyBytes("streaming payload", buffer.slice(0, 6), "abcdef")
        }.await()
    }

    @TestCase
    func closeDelimitedBodyStopsAtTheConfiguredLimitWithoutDeliveringExcess(): Unit {
        spawnScoped {
            let reader = Http1BodyReader(
                Http1BodyFraming.CloseDelimited, ExhaustingReader("abcde"), limits: HttpLimits(maxBodyBytes: 4)
            )
            let buffer = Array<Byte>(8, repeat: 0)
            expectBodyCount("limit-sized read", reader.read(buffer, options: IOOptions()), 4)
            expectBodyBytes("limit-sized payload", buffer.slice(0, 4), "abcd")
            expectBodyCount("limit progress", reader.bodyBytesRead, 4)
            let error = expectBodyFailure(IOErrorKind.LimitExceeded, "close-delimited limit",
                { => reader.read(buffer, options: IOOptions()); () })
            expectBodyCount("limit failure reports no new transfer", error.transferred, 0)
            expectBodyTrue("limited body incomplete", !reader.isComplete)
            expectBodyTrue("limited body not reusable", !reader.isReusable)

            /* A body that ends exactly at the limit is complete and still not reusable. */
            let exact = Http1BodyReader(
                Http1BodyFraming.CloseDelimited, ExhaustingReader("abc"), limits: HttpLimits(maxBodyBytes: 3)
            )
            expectBodyCount("exact-limit read", exact.read(buffer, options: IOOptions()), 3)
            expectBodyCount("exact-limit eof", exact.read(buffer, options: IOOptions()), 0)
            expectBodyTrue("exact-limit complete", exact.isComplete)
            expectBodyTrue("exact-limit not reusable", !exact.isReusable)

            /* A small destination is capped instead of pulling the excess. */
            let capped = Http1BodyReader(
                Http1BodyFraming.CloseDelimited, ExhaustingReader("abcdef"), limits: HttpLimits(maxBodyBytes: 3)
            )
            let wide = Array<Byte>(16, repeat: 0)
            expectBodyCount("capped first read", capped.read(wide, options: IOOptions()), 3)
            expectBodyBytes("capped first payload", wide.slice(0, 3), "abc")
            let _ = expectBodyFailure(IOErrorKind.LimitExceeded, "capped overflow",
                { => capped.read(wide, options: IOOptions()); () })
            expectBodyCount("capped progress never exceeds the limit", capped.bodyBytesRead, 3)
        }.await()
    }

    @TestCase
    func emptyAndZeroLengthBodiesAreCompleteWithoutReading(): Unit {
        spawnScoped {
            let source = DirectBytesReader(ByteView("UNREAD"))
            let empty = Http1BodyReader(Http1BodyFraming.Empty, source)
            expectBodyTrue("empty body is complete", empty.isComplete)
            expectBodyTrue("empty body is reusable", empty.isReusable)
            expectBodyCount("empty body bytes", empty.bodyBytesRead, 0)
            expectBodyCount("empty body read", readBodyText(empty).size, 0)

            let zero = Http1BodyReader(Http1BodyFraming.ContentLength(0), source)
            expectBodyTrue("zero length is complete", zero.isComplete)
            expectBodyTrue("zero length is reusable", zero.isReusable)
            expectBodyCount("zero length read", zero.read(Array<Byte>(4, repeat: 0)), 0)
            expectBodyCount("zero length body bytes", zero.bodyBytesRead, 0)
            zero.validateComplete()
        }.await()
    }

    @TestCase
    func contentLengthDeliversPrefetchedAndLeavesTheNextMessageUnread(): Unit {
        spawnScoped {
            let source = DirectBytesReader(ByteView("SECOND"))
            let reader = Http1BodyReader(
                Http1BodyFraming.ContentLength(5), source, prefetched: ByteView("hello")
            )
            let buffer = Array<Byte>(16, repeat: 0)
            expectBodyCount("first read", reader.read(buffer, options: IOOptions()), 5)
            expectBodyBytes("payload", buffer.slice(0, 5), "hello")
            expectBodyCount("progress", reader.bodyBytesRead, 5)
            expectBodyTrue("fixed body complete", reader.isComplete)
            expectBodyTrue("fixed body reusable", reader.isReusable)
            expectBodyCount("remainder after exact body", reader.messageRemainder.size, 0)
            reader.validateComplete()
            /* The body came from the snapshot, so the stream still holds the next message. */
            expectBodyCount("no body left", reader.read(buffer, options: IOOptions()), 0)
            expectBodyCount("next message unread", source.read(buffer, options: IOOptions()), 6)
            expectBodyBytes("next message", buffer.slice(0, 6), "SECOND")
        }.await()
    }

    @TestCase
    func contentLengthCapsRequestsAndKeepsPipelinedBytesOutOfTheBody(): Unit {
        spawnScoped {
            let reader = Http1BodyReader(
                Http1BodyFraming.ContentLength(3),
                DirectBytesReader(ByteView("XYZ")),
                prefetched: ByteView("abcXYZW")
            )
            let wide = Array<Byte>(16, repeat: 0)
            expectBodyCount("capped read", reader.read(wide, options: IOOptions()), 3)
            expectBodyBytes("capped payload", wide.slice(0, 3), "abc")
            expectBodyBytes("pipelined remainder", reader.messageRemainder.toArray(), "XYZW")
            expectBodyCount("progress excludes pipelined bytes", reader.bodyBytesRead, 3)
            expectBodyTrue("capped body reusable", reader.isReusable)

            let narrow = Http1BodyReader(
                Http1BodyFraming.ContentLength(3),
                DirectBytesReader(ByteView("fXYZ")),
                prefetched: ByteView("de")
            )
            let small = Array<Byte>(1, repeat: 0)
            let text = ArrayList<Byte>()
            while (true) {
                let count = narrow.read(small, options: IOOptions())
                if (count == 0) { break }
                text.add(small[0])
            }
            expectBodyBytes("byte-at-a-time payload", text.toArray(), "def")
            expectBodyCount("byte-at-a-time progress", narrow.bodyBytesRead, 3)
            expectBodyTrue("byte-at-a-time complete", narrow.isComplete)
        }.await()
    }

    @TestCase
    func zeroSizedReadIsNoWorkAndDoesNotConsumeBodyBytes(): Unit {
        spawnScoped {
            let reader = Http1BodyReader(
                Http1BodyFraming.ContentLength(4), DirectBytesReader(ByteView.empty), prefetched: ByteView("data")
            )
            expectBodyCount("empty destination", reader.read(Array<Byte>(0, repeat: 0), options: IOOptions()), 0)
            expectBodyCount("no progress from empty read", reader.bodyBytesRead, 0)
            expectBodyTrue("body still incomplete", !reader.isComplete)
            let buffer = Array<Byte>(8, repeat: 0)
            expectBodyCount("real read", reader.read(buffer, options: IOOptions()), 4)
            expectBodyBytes("payload after empty read", buffer.slice(0, 4), "data")
            expectBodyTrue("complete after real read", reader.isComplete)
        }.await()
    }

    @TestCase
    func aRealEofBeforeContentLengthIsUnexpectedEofAndNotReusable(): Unit {
        spawnScoped {
            let reader = Http1BodyReader(Http1BodyFraming.ContentLength(5), ExhaustingReader("ab"))
            let buffer = Array<Byte>(8, repeat: 0)
            expectBodyCount("truncated read", reader.read(buffer, options: IOOptions()), 2)
            expectBodyBytes("truncated prefix", buffer.slice(0, 2), "ab")
            let error = expectBodyFailure(IOErrorKind.UnexpectedEof, "truncation",
                { => reader.read(buffer, options: IOOptions()); () })
            expectBodyCount("truncation reports no new transfer", error.transferred, 0)
            @Expect(error is Http1TruncatedMessage)
            expectBodyCount("payload progress preserved", reader.bodyBytesRead, 2)
            expectBodyTrue("truncated body incomplete", !reader.isComplete)
            expectBodyTrue("truncated body not reusable", !reader.isReusable)
            let again = expectBodyFailure(IOErrorKind.Faulted, "failed state",
                { => reader.read(buffer, options: IOOptions()); () })
            expectBodyCount("failure retained as cause", again.causes.size, 1)
        }.await()
    }

    @TestCase
    func closeDelimitedBodyMustBeConsumedToEofAndIsNeverReusable(): Unit {
        spawnScoped {
            let reader = Http1BodyReader(
                Http1BodyFraming.CloseDelimited, ExhaustingReader("tail"), prefetched: ByteView("head-")
            )
            let buffer = Array<Byte>(16, repeat: 0)
            expectBodyCount("prefetched read", reader.read(buffer, options: IOOptions()), 5)
            expectBodyBytes("prefetched payload", buffer.slice(0, 5), "head-")
            expectBodyCount("streamed read", reader.read(buffer, options: IOOptions()), 4)
            expectBodyBytes("streamed payload", buffer.slice(0, 4), "tail")
            expectBodyTrue("payload alone cannot prove close-delimited EOF", !reader.isComplete)
            expectBodyCount("eof read", reader.read(buffer, options: IOOptions()), 0)
            expectBodyCount("close-delimited progress", reader.bodyBytesRead, 9)
            expectBodyTrue("close-delimited complete at eof", reader.isComplete)
            expectBodyTrue("closed connection is not reusable", !reader.isReusable)
            expectBodyCount("no remainder for close-delimited", reader.messageRemainder.size, 0)

            let truncated = Http1BodyReader(Http1BodyFraming.CloseDelimited, ExhaustingReader(""))
            expectBodyCount("early close read", truncated.read(buffer, options: IOOptions()), 0)
            expectBodyTrue("early close is complete", truncated.isComplete)
            expectBodyTrue("early close not reusable", !truncated.isReusable)
        }.await()
    }

    @TestCase
    func chunkedBodyDeliversPayloadOnlyAndPreservesTheNextMessage(): Unit {
        spawnScoped {
            let source = DirectBytesReader(ByteView("SECOND"))
            let reader = Http1BodyReader(
                Http1BodyFraming.Chunked, source,
                prefetched: ByteView("4\r\nWiki\r\n5\r\npedia\r\n0\r\nDigest: ok\r\n\r\nGET / HTTP/1.1\r\n")
            )
            let buffer = Array<Byte>(16, repeat: 0)
            let text = ArrayList<Byte>()
            while (true) {
                let count = reader.read(buffer, options: IOOptions())
                if (count == 0) { break }
                for (index in 0..count) { text.add(buffer[index]) }
            }
            expectBodyBytes("chunked payload", text.toArray(), "Wikipedia")
            expectBodyCount("chunked progress excludes framing", reader.bodyBytesRead, 9)
            expectBodyTrue("chunked body complete", reader.isComplete)
            expectBodyTrue("chunked body reusable", reader.isReusable)
            expectBodyBytes("next message remainder", reader.messageRemainder.toArray(), "GET / HTTP/1.1\r\n")
            let trailer = match (reader.trailer) {
                case Some(value) => value
                case None => throw IllegalStateException("missing trailer")
            }
            expectBodyBytes("trailer field preserved",
                trailer.headers.getFirst("digest").getOrThrow().toArray(), "ok")
            reader.validateComplete()
            expectBodyCount("stream not over-read", source.read(buffer, options: IOOptions()), 6)
            expectBodyBytes("next message", buffer.slice(0, 6), "SECOND")
        }.await()
    }

    @TestCase
    func chunkedBodyStreamsFromTheSourceWhenNothingWasPrefetched(): Unit {
        spawnScoped {
            let reader = Http1BodyReader(
                Http1BodyFraming.Chunked, ExhaustingReader("3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n"), readSize: 4
            )
            let buffer = Array<Byte>(2, repeat: 0)
            let text = ArrayList<Byte>()
            while (true) {
                let count = reader.read(buffer, options: IOOptions())
                if (count == 0) { break }
                for (index in 0..count) { text.add(buffer[index]) }
            }
            expectBodyBytes("small-destination chunked payload", text.toArray(), "abcde")
            expectBodyCount("small-destination progress", reader.bodyBytesRead, 5)
            expectBodyTrue("small-destination complete", reader.isComplete)
        }.await()
    }

    @TestCase
    func aSmallDestinationNeverDropsPayloadFromOneDecodedBatch(): Unit {
        spawnScoped {
            /* One source read yields the whole chunked message, so one decoder batch holds "abc". */
            let reader = Http1BodyReader(
                Http1BodyFraming.Chunked, ExhaustingReader("3\r\nabc\r\n0\r\n\r\n"), readSize: 32
            )
            let one = Array<Byte>(1, repeat: 0)
            let text = ArrayList<Byte>()
            while (true) {
                let count = reader.read(one, options: IOOptions())
                if (count == 0) { break }
                text.add(one[0])
                if (text.size < 3) {
                    expectBodyTrue("wire completion is not payload consumption", !reader.isComplete && !reader.isReusable)
                }
            }
            expectBodyBytes("single-byte destinations keep the whole batch", text.toArray(), "abc")
            expectBodyCount("single-byte destination progress", reader.bodyBytesRead, 3)
            expectBodyTrue("single-byte destination complete", reader.isComplete)
        }.await()
    }

    @TestCase
    func chunkedEofBeforeTheFinalChunkIsUnexpectedEofAndNotReusable(): Unit {
        spawnScoped {
            let truncated = Http1BodyReader(Http1BodyFraming.Chunked, ExhaustingReader("3\r\nab"))
            let buffer = Array<Byte>(16, repeat: 0)
            /* The declared chunk's verified prefix is delivered before the EOF is seen. */
            expectBodyCount("truncated chunk prefix", truncated.read(buffer, options: IOOptions()), 2)
            expectBodyBytes("truncated chunk prefix bytes", buffer.slice(0, 2), "ab")
            let inChunk = expectBodyFailure(IOErrorKind.UnexpectedEof, "chunked truncation",
                { => truncated.read(buffer, options: IOOptions()); () })
            @Expect(inChunk is Http1TruncatedMessage)
            let chunks = inChunk.causes
            @Assert(chunks.size, 1)
            @Expect(match (chunks[0] as Http1ChunkException) {
                case Some(value) => match (value.code) {
                    case Http1ChunkErrorCode.UnexpectedEof => true
                    case _ => false
                }
                case None => false
            })
            expectBodyCount("truncated chunk progress", truncated.bodyBytesRead, 2)
            expectBodyTrue("truncated chunked incomplete", !truncated.isComplete)
            expectBodyTrue("truncated chunked not reusable", !truncated.isReusable)

            let noFinalChunk = Http1BodyReader(Http1BodyFraming.Chunked, ExhaustingReader("3\r\nabc\r\n"))
            expectBodyCount("complete chunk delivered", noFinalChunk.read(buffer, options: IOOptions()), 3)
            let atEnd = expectBodyFailure(IOErrorKind.UnexpectedEof, "missing final chunk",
                { => noFinalChunk.read(buffer, options: IOOptions()); () })
            @Expect(atEnd is Http1TruncatedMessage)
            expectBodyCount("delivered payload retained", noFinalChunk.bodyBytesRead, 3)
            expectBodyTrue("missing final chunk not reusable", !noFinalChunk.isReusable)
        }.await()
    }

    @TestCase
    func stoppingBeforeReadingTheBodyDoesNotImplyPeerTruncation(): Unit {
        let source = ExhaustingReader("abc")
        let reader = Http1BodyReader(Http1BodyFraming.ContentLength(3), source)
        let error = expectBodyFailure(IOErrorKind.UnexpectedEof, "local release without reading", { =>
            reader.validateComplete()
        })
        @Expect(!(error is Http1TruncatedMessage))
        @Expect(reader.bodyBytesRead, 0)
    }

    @TestCase
    func endOfStreamDoesNotHideAlreadyInvalidChunkSizeOrTrailer(): Unit {
        for (encoded in ["Z", "Z\r", "Z\r\n"]) {
            let body = Http1BodyReader(Http1BodyFraming.Chunked, ExhaustingReader(encoded))
            let error = @AssertThrows[Http1ChunkException](body.read(Array<Byte>(5, repeat: 0u8)))
            @Expect(match (error.code) { case Http1ChunkErrorCode.InvalidChunkSize => true; case _ => false })
            @Expect(body.bodyBytesRead, 0)
            @Expect(!body.isReusable)
        }
        let trailer = Http1BodyReader(Http1BodyFraming.Chunked, ExhaustingReader("0\r\nInvalid field\r"))
        let error = @AssertThrows[Http1ChunkException](trailer.read(Array<Byte>(5, repeat: 0u8)))
        @Expect(match (error.code) { case Http1ChunkErrorCode.InvalidTrailer => true; case _ => false })
        let validPrefix = Http1BodyReader(Http1BodyFraming.Chunked, ExhaustingReader("3\r"))
        let truncated = @AssertThrows[IOException](validPrefix.read(Array<Byte>(5, repeat: 0u8)))
        @Expect(truncated is Http1TruncatedMessage)
    }

    @TestCase
    func socketFailurePreservesOnlyDeliveredChunkedPayloadAndExplicitReason(): Unit {
        let source = FaultingReader("3\r\n", "abc\r\n", failureKind: IOErrorKind.Other, reason: Some(IOFailureReason.SocketReset))
        let reader = Http1BodyReader(Http1BodyFraming.Chunked, source, readSize: 8)
        let bytes = Array<Byte>(2, repeat: b'X')
        let reported = expectBodyFailure(IOErrorKind.Other, "socket reset after chunk prefix", { => let _ = reader.read(bytes) })
        let original = source.lastFailure.getOrThrow()
        @Expect(reported.transferred, 2)
        @Expect(original.transferred, 5)
        @Expect(reported.nativeStatus, original.nativeStatus)
        @Expect(reported.failureReason == Some(IOFailureReason.SocketReset))
        let causes = reported.causes
        @Assert(causes.size, 1)
        @Expect(refEq(causes[0], original))
        @Expect(bytes, [b'a', b'b'])
        @Expect(reader.bodyBytesRead, 2)
        @Expect(!reader.isReusable && !reader.isComplete)
        let repeated = expectBodyFailure(IOErrorKind.Faulted, "no replay of lost payload", { => let _ = reader.read(bytes) })
        @Expect(repeated.transferred, 0)
        @Expect(repeated.failureReason.isNone() && refEq(repeated.causes[0], original))

        let exactSource = FaultingReader("", "ab", failureKind: IOErrorKind.Other, reason: Some(IOFailureReason.SocketReset))
        let exact = Http1BodyReader(Http1BodyFraming.Chunked, exactSource, prefetched: ByteView("3\r\n"), readSize: 8)
        let unwrapped = expectBodyFailure(IOErrorKind.Other, "equal progress preserves error identity", { =>
            let _ = exact.read(bytes)
        })
        @Expect(refEq(unwrapped, exactSource.lastFailure.getOrThrow()))
        @Expect(unwrapped.failureReason == Some(IOFailureReason.SocketReset))
        @Expect(unwrapped.transferred, 2)
    }

    @TestCase
    func chunkedFramingErrorIsReportedAndTheStreamStops(): Unit {
        spawnScoped {
            let reader = Http1BodyReader(Http1BodyFraming.Chunked, ExhaustingReader("Z\r\n"))
            var rejected = false
            try {
                let _ = reader.read(Array<Byte>(8, repeat: 0), options: IOOptions())
            } catch (_: Http1ChunkException) {
                rejected = true
            }
            expectBodyTrue("malformed chunk size rejected", rejected)
            expectBodyTrue("framing failure incomplete", !reader.isComplete)
            expectBodyTrue("framing failure not reusable", !reader.isReusable)
            let _ = expectBodyFailure(IOErrorKind.Faulted, "failed chunked state",
                { => reader.read(Array<Byte>(8, repeat: 0), options: IOOptions()); () })
        }.await()
    }

    @TestCase
    func pipeCancellationWinsOverBufferedBytesAndLosesNothing(): Unit {
        spawnScoped {
            let (reader, writer) = pipeDirect(64)
            let body = Http1BodyReader(Http1BodyFraming.ContentLength(5), reader)
            let buffer = Array<Byte>(8, repeat: 0x58)
            try {
                expectBodyCount("pipe accepted body", writer.write(ByteView("hello")), 5)
                let source = CancellationSource()
                source.cancel()
                let _ = expectBodyFailure(IOErrorKind.Cancelled, "cancelled body read", { =>
                    body.read(buffer, options: IOOptions(token: source.token))
                    ()
                })
                expectBodyTrue("cancellation left destination untouched", buffer[0] == 0x58 && buffer[7] == 0x58)
                expectBodyCount("cancellation is not progress", body.bodyBytesRead, 0)
                expectBodyTrue("cancelled body incomplete", !body.isComplete)
                /* The buffered bytes are still deliverable under a live token. */
                expectBodyCount("live read", body.read(buffer, options: IOOptions()), 5)
                expectBodyBytes("buffered payload", buffer.slice(0, 5), "hello")
                expectBodyCount("progress after live read", body.bodyBytesRead, 5)
                expectBodyTrue("pipe body complete", body.isComplete)
            } finally {
                writer.abort()
                reader.abort()
            }
        }.await()
    }

    @TestCase
    func pipeEofBeforeContentLengthIsDetectedWithoutClosingThePipe(): Unit {
        spawnScoped {
            let (reader, writer) = pipeDirect(64)
            let body = Http1BodyReader(Http1BodyFraming.ContentLength(5), reader)
            let buffer = Array<Byte>(8, repeat: 0)
            try {
                expectBodyCount("pipe write", writer.write(ByteView("ab")), 2)
                writer.shutdownWrite()
                expectBodyCount("short read", body.read(buffer, options: IOOptions()), 2)
                let _ = expectBodyFailure(IOErrorKind.UnexpectedEof, "pipe truncation",
                    { => body.read(buffer, options: IOOptions()); () })
                expectBodyCount("pipe progress", body.bodyBytesRead, 2)
                expectBodyTrue("pipe truncation not reusable", !body.isReusable)
                expectBodyTrue("borrowed pipe stays open", !reader.isClosed())
            } finally {
                writer.abort()
                reader.abort()
            }
        }.await()
    }

    @TestCase
    func aForeignClockDeadlineIsAnArgumentErrorBeforeDelivery(): Unit {
        spawnScoped {
            let body = Http1BodyReader(
                Http1BodyFraming.ContentLength(3), DirectBytesReader(ByteView.empty), prefetched: ByteView("abc")
            )
            let alienDue = MonotonicInstant(MonoTime.now(), domain: ClockDomain())
            let buffer = Array<Byte>(4, repeat: 0x58)
            var rejected = false
            try {
                let _ = body.read(buffer, options: IOOptions(deadline: Some(alienDue)))
            } catch (_: IllegalArgumentException) {
                rejected = true
            }
            expectBodyTrue("foreign deadline rejected", rejected)
            expectBodyCount("rejected deadline is not progress", body.bodyBytesRead, 0)
            expectBodyTrue("rejected deadline copied nothing", buffer[0] == 0x58)
            /* A same-domain deadline still reads the buffered body. */
            let due = body.clock.now() + Duration.second * 60
            expectBodyCount("same-domain deadline read", body.read(buffer, options: IOOptions(deadline: Some(due))), 3)
            expectBodyBytes("same-domain payload", buffer.slice(0, 3), "abc")
        }.await()
    }

    @TestCase
    func faultyLowerReadKeepsVerifiedProgressAndTheOriginalError(): Unit {
        spawnScoped {
            let source = FaultingReader("ab", "cd")
            let body = Http1BodyReader(Http1BodyFraming.ContentLength(6), source)
            let buffer = Array<Byte>(8, repeat: 0)
            expectBodyCount("verified prefix", body.read(buffer, options: IOOptions()), 2)
            let caught = expectBodyFailure(IOErrorKind.Faulted, "lower failure",
                { => body.read(buffer, options: IOOptions()); () })
            expectBodyBytes("child wrote its prefix", buffer.slice(0, 2), "cd")
            expectBodyCount("failure reports its verified prefix", caught.transferred, 2)
            expectBodyTrue("original error retained", refEq(caught, source.lastFailure.getOrThrow()))
            expectBodyCount("payload progress includes verified prefix", body.bodyBytesRead, 4)
            expectBodyTrue("failed body not reusable", !body.isReusable)
        }.await()
    }

    @TestCase
    func faultyChunkedReadCountsDecodedPayloadAndKeepsTheCause(): Unit {
        spawnScoped {
            let source = FaultingReader("", "3\r\nab")
            let body = Http1BodyReader(Http1BodyFraming.Chunked, source)
            let buffer = Array<Byte>(8, repeat: 0)
            let caught = expectBodyFailure(IOErrorKind.Faulted, "chunked lower failure",
                { => body.read(buffer, options: IOOptions()); () })
            expectBodyCount("decoded payload delivered", caught.transferred, 2)
            expectBodyBytes("decoded payload bytes", buffer.slice(0, 2), "ab")
            expectBodyCount("chunked progress is decoded payload", body.bodyBytesRead, 2)
            expectBodyCount("cause is the lower failure", caught.causes.size, 1)
            expectBodyTrue("native failure status survives framing conversion", caught.nativeStatus == 54)
            let cause = (caught.causes[0] as IOException).getOrThrow()
            expectBodyCount("lower failure kept its raw count", cause.transferred, 5)
            expectBodyTrue("failed chunked body not reusable", !body.isReusable)
        }.await()
    }

    @TestCase
    func tunnelFramingIsRejectedWithoutConsumingData(): Unit {
        spawnScoped {
            let source = DirectBytesReader(ByteView("TUNNEL"))
            var rejected = false
            try {
                let _ = Http1BodyReader(Http1BodyFraming.Tunnel, source)
            } catch (_: IllegalArgumentException) {
                rejected = true
            }
            expectBodyTrue("tunnel rejected", rejected)
            let buffer = Array<Byte>(8, repeat: 0)
            expectBodyCount("tunnel bytes untouched", source.read(buffer, options: IOOptions()), 6)
            expectBodyBytes("tunnel bytes", buffer.slice(0, 6), "TUNNEL")
        }.await()
    }

    @TestCase
    func closeDelimitedProbeNeverReportsItsScratchByteAsPayload(): Unit {
        spawnScoped {
            let source = FaultingReader("a", "x")
            let body = Http1BodyReader(Http1BodyFraming.CloseDelimited, source, limits: HttpLimits(maxBodyBytes: 1))
            let buffer = Array<Byte>(1, repeat: 0x58)
            expectBodyCount("one real payload byte", body.read(buffer), 1)
            let error = expectBodyFailure(IOErrorKind.Faulted, "one-byte EOF probe", { => body.read(buffer); () })
            expectBodyCount("no probe byte reached the caller", error.transferred, 0)
            expectBodyCount("prior delivery remains exact", body.bodyBytesRead, 1)
            expectBodyBytes("probe never changed destination", buffer, "a")
            expectBodyTrue("probe failure has original native status", error.nativeStatus == 54)
            expectBodyTrue("original failing probe retained", error.causes.size == 1 &&
                refEq(error.causes[0], source.lastFailure.getOrThrow()))
        }.await()
    }

    @TestCase
    func validateCompleteRejectsAnUnfinishedBodyAndStaysFailed(): Unit {
        spawnScoped {
            let body = Http1BodyReader(
                Http1BodyFraming.ContentLength(4), DirectBytesReader(ByteView.empty), prefetched: ByteView("ab")
            )
            let buffer = Array<Byte>(4, repeat: 0)
            expectBodyCount("partial body", body.read(buffer, options: IOOptions()), 2)
            let error = expectBodyFailure(IOErrorKind.UnexpectedEof, "incomplete validation",
                { => body.validateComplete() })
            expectBodyCount("validation reports no new transfer", error.transferred, 0)
            expectBodyTrue("validation failure not reusable", !body.isReusable)
            let _ = expectBodyFailure(IOErrorKind.Faulted, "validated-failed state",
                { => body.read(buffer, options: IOOptions()); () })
        }.await()
    }
}
