/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http1/chunked_test.cj, under Apache-2.0. Modified for Oros: byte views, caller-storage reuse and test-only imports.
 */
package oros.http

@When[test]
import std.collection.ArrayList
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*
@When[test]
import oros.bytes.ByteView

@When[test]
@Test
class Http1ChunkedCodecTest {
    @TestCase
    func decoderStreamsDataExtensionsTrailersAndRemainder(): Unit {
        let decoder = Http1ChunkedDecoder()
        let batch = decoder.feed(
            ByteView("4;foo=bar\r\nWiki\r\n5; quoted=\"x\\\"y\"\r\npedia\r\n0\r\nDigest: ok\r\nX-End: yes\r\n\r\nNEXT")
        )

        @Expect(String.fromUtf8(batch.data.toArray()), "Wikipedia")
        @Expect(batch.complete)
        @Expect(String.fromUtf8(batch.remaining.toArray()), "NEXT")
        let trailer = match (batch.trailer) {
            case Some(value) => value
            case None => throw Exception("missing trailer")
        }
        @Expect(trailer.headers.getFirst("digest"), Some("ok"))
        @Expect(trailer.headers.getFirst("x-end"), Some("yes"))
        decoder.finish()
    }

    @TestCase
    func decoderHandlesEveryBoundaryOneByteAtATime(): Unit {
        let decoder = Http1ChunkedDecoder()
        let wire = "3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n".toArray()
        let output = ArrayList<Byte>()
        var completed = false
        for (byte in wire) {
            let batch = decoder.feed(ByteView([byte]))
            for (i in 0..batch.data.size) { output.add(batch.data[i]) }
            if (batch.complete) { completed = true }
        }
        @Expect(String.fromUtf8(output.toArray()), "abcde")
        @Expect(completed)
        decoder.finish()
    }

    @TestCase
    func encoderProducesCanonicalChunksAndBoundedTrailers(): Unit {
        @Expect(
            String.fromUtf8(encodeHttp1Chunk(ByteView("0123456789"), extension: Some("foo=bar"))),
            "a;foo=bar\r\n0123456789\r\n"
        )
        let trailer = HttpTrailer(headers: HttpHeaders.builder()
            .add("Digest", "sha-256=value")
            .add("X-End", "yes")
            .build())
        @Expect(
            String.fromUtf8(encodeHttp1FinalChunk(trailer: trailer)),
            "0\r\nDigest: sha-256=value\r\nX-End: yes\r\n\r\n"
        )
    }

    @TestCase
    func rejectsInvalidSizeExtensionAndTerminators(): Unit {
        expectChunkFailure(Http1ChunkErrorCode.InvalidChunkSize, "z\r\n")
        expectChunkFailure(Http1ChunkErrorCode.InvalidChunkSize, "8000000000000000\r\n")
        expectChunkFailure(Http1ChunkErrorCode.InvalidChunkExtension, "1;=bad\r\n")
        expectChunkFailure(Http1ChunkErrorCode.InvalidChunkExtension, "1;foo=\"open\r\n")
        expectChunkFailure(Http1ChunkErrorCode.InvalidChunkExtension, "1;q=\"\\\u{7f}\"\r\n")
        let escaped = Http1ChunkedDecoder().feed(ByteView("1;q=\"\\\t\"\r\na\r\n0\r\n\r\n"))
        @Expect(escaped.complete && String.fromUtf8(escaped.data.toArray()) == "a")
        expectChunkFailure(Http1ChunkErrorCode.InvalidChunkTerminator, "1\r\naX")
        expectChunkFailure(Http1ChunkErrorCode.InvalidChunkTerminator, "1\na\r\n")
    }

    @TestCase
    func enforcesBodyChunkLineAndTrailerBounds(): Unit {
        expectChunkFailure(
            Http1ChunkErrorCode.BodyTooLarge,
            "3\r\n",
            limits: HttpLimits(maxBodyBytes: 2)
        )
        expectChunkFailure(
            Http1ChunkErrorCode.ChunkLineTooLong,
            "1;extension=long\r\n",
            limits: HttpLimits(maxChunkLineBytes: 4)
        )
        expectChunkFailure(
            Http1ChunkErrorCode.TrailerTooLarge,
            "0\r\nA: 1\r\nB: 2\r\n\r\n",
            limits: HttpLimits(maxTrailerCount: 1)
        )

        var encodeBodyRejected = false
        try {
            let _ = encodeHttp1Chunk(ByteView("abc"), limits: HttpLimits(maxBodyBytes: 2))
        } catch (error: Http1ChunkException) {
            encodeBodyRejected = sameChunkCode(error.code, Http1ChunkErrorCode.BodyTooLarge)
        }
        @Expect(encodeBodyRejected)

        var encodeLineRejected = false
        try {
            let _ = encodeHttp1Chunk(
                ByteView("a"), extension: Some("extension=long"), limits: HttpLimits(maxChunkLineBytes: 4)
            )
        } catch (error: Http1ChunkException) {
            encodeLineRejected = sameChunkCode(error.code, Http1ChunkErrorCode.ChunkLineTooLong)
        }
        @Expect(encodeLineRejected)
    }

    @TestCase
    func streamingResponseKeepsEachChunkBoundedWithoutALifetimeCeiling(): Unit {
        let decoder = Http1ChunkedDecoder(
            HttpLimits(maxBodyBytes: 2), streamingResponse: true
        )
        let first = decoder.feed(ByteView("2\r\nab\r\n"))
        @Expect(String.fromUtf8(first.data.toArray()), "ab")
        @Expect(!first.complete)
        let second = decoder.feed(ByteView("2\r\ncd\r\n0\r\n\r\n"))
        @Expect(String.fromUtf8(second.data.toArray()), "cd")
        @Expect(second.complete)
    }

    @TestCase
    func rejectsForbiddenOrFoldedTrailers(): Unit {
        expectChunkFailure(Http1ChunkErrorCode.InvalidTrailer, "0\r\nContent-Length: 1\r\n\r\n")
        expectChunkFailure(Http1ChunkErrorCode.InvalidTrailer, "0\r\nDigest: a\r\n folded\r\n\r\n")
    }

    @TestCase
    func eofAndPostCompletionUseFailClosedStates(): Unit {
        let incomplete = Http1ChunkedDecoder()
        let _ = incomplete.feed(ByteView("2\r\na"))
        var eofRejected = false
        try {
            incomplete.finish()
        } catch (error: Http1ChunkException) {
            eofRejected = sameChunkCode(error.code, Http1ChunkErrorCode.UnexpectedEof)
        }
        @Expect(eofRejected)

        let complete = Http1ChunkedDecoder()
        let _ = complete.feed(ByteView("0\r\n\r\n"))
        var reuseRejected = false
        try {
            let _ = complete.feed(ByteView.empty)
        } catch (error: Http1ChunkException) {
            reuseRejected = sameChunkCode(error.code, Http1ChunkErrorCode.DecoderAlreadyCompleted)
        }
        @Expect(reuseRejected)
    }

    @TestCase
    func aFramingErrorCannotBeFollowedByAReplacementMessage(): Unit {
        let decoder = Http1ChunkedDecoder()
        var malformed = false
        try { decoder.feed(ByteView("Z\r\n")) }
        catch (error: Http1ChunkException) {
            malformed = sameChunkCode(error.code, Http1ChunkErrorCode.InvalidChunkSize)
        }
        @Expect(malformed)
        var refused = false
        try { decoder.feed(ByteView("0\r\n\r\n")) }
        catch (error: Http1ChunkException) {
            refused = sameChunkCode(error.code, Http1ChunkErrorCode.DecoderFailed)
        }
        @Expect(refused)
    }

    @TestCase
    func emptyTrailersStillRequireTwoFramingBytes(): Unit {
        let limits = HttpLimits(maxTrailerBytes: 1)
        expectChunkFailure(Http1ChunkErrorCode.TrailerTooLarge, "0\r\n\r\n", limits: limits)
        var refused = false
        try { encodeHttp1FinalChunk(limits: limits) }
        catch (error: Http1ChunkException) {
            refused = sameChunkCode(error.code, Http1ChunkErrorCode.TrailerTooLarge)
        }
        @Expect(refused)
    }

    @TestCase
    func trailerWireLimitRoundTripsAtTheSameBoundary(): Unit {
        let trailer = HttpTrailer(headers: HttpHeaders.builder().add("X", "aa").build())
        let exact = HttpLimits(maxHeaderLineBytes: 7)
        let encoded = encodeHttp1FinalChunk(trailer: trailer, limits: exact)
        let decoded = Http1ChunkedDecoder(limits: exact).feed(ByteView(encoded))
        @Expect(decoded.complete)
        @Expect(decoded.trailer.getOrThrow().headers.getFirst("x"), Some("aa"))
        let short = HttpLimits(maxHeaderLineBytes: 6)
        let refused = try { encodeHttp1FinalChunk(trailer: trailer, limits: short); false }
            catch (error: Http1ChunkException) { sameChunkCode(error.code, Http1ChunkErrorCode.TrailerTooLarge) }
        @Expect(refused)
        expectChunkFailure(Http1ChunkErrorCode.TrailerTooLarge, String.fromUtf8(encoded), limits: short)
    }

    @TestCase
    func decodeBatchesOwnDataAndRemainingBytes(): Unit {
        let wire = "1\r\na\r\n0\r\n\r\nrest".toArray()
        let batch = Http1ChunkedDecoder().feed(ByteView(wire))
        wire[3] = b'x'
        wire[wire.size - 4] = b'X'
        @Expect(String.fromUtf8(batch.data.toArray()), "a")
        @Expect(String.fromUtf8(batch.remaining.toArray()), "rest")
        let copiedData = batch.data.toArray()
        let copiedRemainder = batch.remaining.toArray()
        copiedData[0] = b'X'
        copiedRemainder[0] = b'X'
        @Expect(String.fromUtf8(batch.data.toArray()), "a")
        @Expect(String.fromUtf8(batch.remaining.toArray()), "rest")
    }
}

@When[test]
private func expectChunkFailure(
    code: Http1ChunkErrorCode,
    wire: String,
    limits!: HttpLimits = HttpLimits()
): Unit {
    var matched = false
    try {
        let _ = Http1ChunkedDecoder(limits: limits).feed(ByteView(wire))
    } catch (error: Http1ChunkException) {
        matched = sameChunkCode(error.code, code)
    }
    @Expect(matched)
}

@When[test]
private func sameChunkCode(left: Http1ChunkErrorCode, right: Http1ChunkErrorCode): Bool {
    match ((left, right)) {
        case (Http1ChunkErrorCode.InvalidChunkSize, Http1ChunkErrorCode.InvalidChunkSize) => true
        case (Http1ChunkErrorCode.ChunkLineTooLong, Http1ChunkErrorCode.ChunkLineTooLong) => true
        case (Http1ChunkErrorCode.InvalidChunkExtension, Http1ChunkErrorCode.InvalidChunkExtension) => true
        case (Http1ChunkErrorCode.InvalidChunkTerminator, Http1ChunkErrorCode.InvalidChunkTerminator) => true
        case (Http1ChunkErrorCode.BodyTooLarge, Http1ChunkErrorCode.BodyTooLarge) => true
        case (Http1ChunkErrorCode.InvalidTrailer, Http1ChunkErrorCode.InvalidTrailer) => true
        case (Http1ChunkErrorCode.TrailerTooLarge, Http1ChunkErrorCode.TrailerTooLarge) => true
        case (Http1ChunkErrorCode.UnexpectedEof, Http1ChunkErrorCode.UnexpectedEof) => true
        case (Http1ChunkErrorCode.DecoderAlreadyCompleted, Http1ChunkErrorCode.DecoderAlreadyCompleted) => true
        case (Http1ChunkErrorCode.DecoderFailed, Http1ChunkErrorCode.DecoderFailed) => true
        case _ => false
    }
}
