/*
 * File-service handler regression tests.
 *
 * Adapted from Wirestack `src/http/file_handler_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros: the handler is exercised over an in-memory `HttpFileRoot`
 * instead of the native shim, so the assertions describe the handler's own
 * decisions (status, headers, streaming body, staged publication) rather than
 * the C shim's errno mapping. Every case answers through a real
 * `Http1ServerConnection`, because the framing field and the ownership of an
 * opened reader are the server's, not a response value's: these tests would
 * have passed while the emitted `Content-Length` made the server refuse every
 * answer.
 */

package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.spawnScoped
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.collection.ArrayList
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* One opened download stream that records its own retirement. */
@When[test]
private class MemoryFileStream <: HttpFileStream {
    private let bytes: Array<Byte>
    private var offset: Int64 = 0
    private var closed = false
    let closes = ArrayList<Int64>()
    let abortCalls = ArrayList<Int64>()

    init(bytes: Array<Byte>) { this.bytes = bytes }
    prop bytesRead: Int64 { get() { offset } }

    public prop clock: Clock { get() { SystemClock() } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.checkClock(clock)
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
        if (destination.size == 0) { return 0 }
        let count = min(destination.size, bytes.size - offset)
        for (index in 0..count) { destination[index] = bytes[offset + index] }
        offset += count
        count
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        if (!closed) {
            closed = true
            closes.add(1)
        }
    }

    public func abort(): Unit {
        if (!closed) {
            closed = true
            abortCalls.add(1)
        }
    }

    public func isClosed(): Bool { closed }
}

/* An in-memory root: reads return registrable files, uploads stage then publish. */
@When[test]
private class MemoryFileRoot <: HttpFileRoot {
    let files = ArrayList<(String, Array<Byte>)>()
    var aborted: Int64 = 0
    var openedPaths = ArrayList<String>()
    var begunUploads = ArrayList<String>()
    let readers = ArrayList<MemoryFileStream>()
    var abortThrows = false
    let uploads = ArrayList<MemoryUpload>()
    /* Fails the write of the Nth staged upload, after it exists. */
    var failWrite: Int64 = -1
    let optionsSeen = ArrayList<IOOptions>()

    func put(name: String, bytes: Array<Byte>): Unit { files.add((name, bytes.clone())) }

    public func openRead(relativePath: String, maximumBytes: Int64,
        options!: IOOptions = IOOptions()): HttpFileReader {
        optionsSeen.add(options)
        openedPaths.add(relativePath)
        for (entry in files) {
            if (entry[0] == relativePath) {
                let stream = MemoryFileStream(entry[1].clone())
                readers.add(stream)
                return HttpFileReader(stream, entry[1].size)
            }
        }
        throw HttpFileException(HttpFileErrorCode.NotFound, "missing")
    }

    public func beginUpload(filename: String, maximumBytes: Int64,
        options!: IOOptions = IOOptions()): HttpFileUpload {
        optionsSeen.add(options)
        begunUploads.add(filename)
        let staged = MemoryUpload(this, filename, maximumBytes)
        staged.failOnWrite = uploads.size == failWrite
        uploads.add(staged)
        staged
    }
}

@When[test]
private class MemoryUpload <: HttpFileUpload {
    private let root: MemoryFileRoot
    private let filename: String
    private let maximumBytes: Int64
    private let storage = ArrayList<Byte>()
    private var committed = false
    private var aborted = false
    var failOnWrite = false
    var writeCalls = 0
    prop wasAborted: Bool { get() { aborted } }

    init(root: MemoryFileRoot, filename: String, maximumBytes: Int64) {
        this.root = root
        this.filename = filename
        this.maximumBytes = maximumBytes
    }

    public func write(bytes: ByteView, options!: IOOptions = IOOptions()): Unit {
        if (committed || aborted) { throw HttpFileException(HttpFileErrorCode.StorageFailure, "closed") }
        writeCalls++
        if (failOnWrite) { throw HttpFileException(HttpFileErrorCode.StorageFailure, "write") }
        if (storage.size + bytes.size > maximumBytes) {
            throw HttpFileException(HttpFileErrorCode.TooLarge, "bound")
        }
        for (index in 0..bytes.size) { storage.add(bytes[index]) }
    }

    public func commit(options!: IOOptions = IOOptions()): Unit {
        if (committed || aborted) { throw HttpFileException(HttpFileErrorCode.StorageFailure, "closed") }
        for (entry in root.files) {
            if (entry[0] == filename) {
                throw HttpFileException(HttpFileErrorCode.AlreadyExists, "exists")
            }
        }
        committed = true
        root.files.add((filename, storage.toArray()))
    }

    public func abort(): Unit {
        if (!committed) {
            if (!aborted) {
                root.aborted++
                aborted = true
                if (root.abortThrows) { throw HttpFileException(HttpFileErrorCode.StorageFailure, "abort") }
            }
        }
    }
}

/*
 * A scripted HTTP/1.1 peer: it serves one request head, optionally an upload
 * body that may only be read after a `100 Continue`, and records every byte the
 * server writes. `failBodyWrites` makes the transport refuse every write after the head
 * boundary, which is how a body-write failure is placed after a good head.
 */
@When[test]
private class FilePeer <: DirectReader & DirectWriter & DirectResource {
    private let head: ByteView
    private var upload: ByteView
    private let reply = ByteBuffer()
    private var headOffset = 0
    private var uploadOffset = 0
    var failBodyWrites = false
    var expectContinue = false
    var terminations = 0
    var continueObserved = false

    init(head: String, upload!: String = "") {
        this.head = ByteView(head)
        this.upload = ByteView(upload)
    }

    static func binary(head: String, upload: Array<Byte>,
        expectContinue!: Bool = false): FilePeer {
        let peer = FilePeer(head)
        peer.upload = ByteView(upload)
        peer.expectContinue = expectContinue
        peer
    }

    public prop clock: Clock { get() { SystemClock() } }
    public func isClosed(): Bool { terminations != 0 }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.checkClock(clock)
        if (headOffset < head.size) {
            let count = min(destination.size, head.size - headOffset)
            head.slice(headOffset, count).copyTo(destination, destinationOffset: 0)
            headOffset += count
            return count
        }
        if (upload.size == 0) { return 0 }
        if (expectContinue && !text().endsWith("HTTP/1.1 100 Continue\r\n\r\n")) {
            throw IllegalStateException("The peer has not sent 100 Continue")
        }
        if (text().endsWith("HTTP/1.1 100 Continue\r\n\r\n")) { continueObserved = true }
        let count = min(destination.size, upload.size - uploadOffset)
        upload.slice(uploadOffset, count).copyTo(destination, destinationOffset: 0)
        uploadOffset += count
        count
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        options.checkClock(clock)
        if (failBodyWrites && endsWithHeadTerminator()) {
            throw IOException(IOErrorKind.Faulted, 0, nativeStatus: 5)
        }
        reply.append(source)
        source.size
    }

    public func close(options!: IOOptions = IOOptions()): Unit { terminations++ }
    public func abort(): Unit { terminations++ }

    func text(): String { String.fromUtf8(reply.toArray()) }
    func raw(): Array<Byte> { reply.toArray() }

    /* True once the recorded bytes end exactly at a message head boundary. */
    private func endsWithHeadTerminator(): Bool {
        let bytes = reply.toArray()
        if (bytes.size < 4) { return false }
        bytes[bytes.size - 4] == b'\r' && bytes[bytes.size - 3] == b'\n' &&
            bytes[bytes.size - 2] == b'\r' && bytes[bytes.size - 1] == b'\n'
    }
    func headText(): String {
        let bytes = reply.toArray()
        String.fromUtf8(bytes.slice(0, headEndOf(bytes)))
    }
    func serve(): Http1ServerConnection {
        Http1ServerConnection(HttpDuplex(this, this, this), ownership: Http1ConnectionOwnership.Owned)
    }
}

@When[test]
private func multipartUploadBody(boundary: String,
    filename: ?String, payload: Array<Byte>): Array<Byte> {
    var head = "--${boundary}\r\nContent-Disposition: form-data; name=\"file\""
    if (let Some(name) <- filename) { head += "; filename=\"${name}\"" }
    head += "\r\nContent-Type: application/octet-stream\r\n\r\n"
    let prefix = head.toArray()
    let closing = "\r\n--${boundary}--\r\n".toArray()
    let output = Array<Byte>(prefix.size + payload.size + closing.size, repeat: 0u8)
    for (index in 0..prefix.size) { output[index] = prefix[index] }
    for (index in 0..payload.size) { output[prefix.size + index] = payload[index] }
    for (index in 0..closing.size) { output[prefix.size + payload.size + index] = closing[index] }
    output
}

@When[test]
private func uploadHead(boundary: String, length: Int64, continueExpected!: Bool = false,
    method!: String = "POST"): String {
    let expect = if (continueExpected) { "Expect: 100-Continue\r\n" } else { "" }
    "${method} /upload HTTP/1.1\r\nHost: example.test\r\nContent-Type: multipart/form-data; boundary=\"${boundary}\"\r\n${expect}Content-Length: ${length}\r\n\r\n"
}

@When[test]
private func getHead(path: String, method!: String = "GET", body!: String = ""): String {
    if (body.size == 0) { "${method} ${path} HTTP/1.1\r\nHost: example.test\r\n\r\n" }
    else { "${method} ${path} HTTP/1.1\r\nHost: example.test\r\nContent-Length: ${body.size}\r\n\r\n${body}" }
}

/* The number of times `needle` occurs in `text`, so a duplicated field is visible. */
@When[test]
private func occurrences(text: String, needle: String): Int64 {
    let haystack = text.toArray()
    let target = needle.toArray()
    var found: Int64 = 0
    var start: Int64 = 0
    while (start + target.size <= haystack.size) {
        var matched = true
        for (index in 0..target.size) {
            if (haystack[start + index] != target[index]) {
                matched = false
                break
            }
        }
        if (matched) {
            found++
            start += target.size
        } else {
            start++
        }
    }
    found
}

/* The offset just past the head terminator, so the recorded bytes can be split. */
@When[test]
private func headEndOf(wire: String): Int64 { headEndOf(wire.toArray()) }

@When[test]
private func headEndOf(bytes: Array<Byte>): Int64 {
    let marker = "\r\n\r\n".toArray()
    var start: Int64 = 0
    while (start + marker.size <= bytes.size) {
        var matched = true
        for (index in 0..marker.size) {
            if (bytes[start + index] != marker[index]) {
                matched = false
                break
            }
        }
        if (matched) { return start + marker.size }
        start++
    }
    throw IllegalStateException("the response has no head terminator")
}

@Test
class HttpFileHandlerTest {
    // Wirestack src/http/body_test.cj, d496a242. Verify ownership as well as bytes.
    @TestCase
    func fileBodyStreamsAndReopensWithoutEagerReads(): Unit {
        spawnScoped { verifyReplayReaders() }.await()
    }

    private func verifyReplayReaders(): Unit {
        let root = MemoryFileRoot()
        root.put("body", "streamed-file".toArray())
        let file = HttpFileBody(root, "body", maximumBytes: 13)
        @Expect(root.readers[0].isClosed())
        @Expect(root.readers[0].bytesRead, 0)
        // In split -O2 tests alpha.15 devirtualizes these reads to MemoryFileStream,
        // bypassing the private bounded stream returned by the production package.
        let first = blackBox(file.open())
        try {
            let second = blackBox(file.open())
            try {
                let prefix = Array<Byte>(3, repeat: 0)
                @Expect(first.read(prefix, options: IOOptions()), 3)
                @Expect(String.fromUtf8(prefix), "str")
                let rest = Array<Byte>(10, repeat: 0)
                @Expect(first.read(rest, options: IOOptions()), 10)
                @Expect(String.fromUtf8(rest), "eamed-file")
                let whole = Array<Byte>(13, repeat: 0)
                @Expect(second.read(whole, options: IOOptions()), 13)
                @Expect(String.fromUtf8(whole), "streamed-file")
            } finally { second.close(options: IOOptions()) }
        } finally { first.close(options: IOOptions()) }
        let foreignBudget = IOOptions(deadline: Some(ManualClock().now()))
        let _ = @AssertThrows[IllegalArgumentException](first.read([], options: foreignBudget))
        let closed = @AssertThrows[IOException](first.read([0u8], options: IOOptions()))
        @Expect(closed.kind == IOErrorKind.Closed && closed.transferred == 0)
        @Expect(root.readers.toArray().all({ stream => stream.closes.size == 1 }))
    }

    @TestCase
    func fileBodyRejectsOversizeAndChangesBeforeOpen(): Unit {
        let root = MemoryFileRoot()
        root.put("body", "before".toArray())
        let _ = @AssertThrows[IllegalArgumentException](HttpFileBody(root, "body", maximumBytes: -1))
        let unsafePath = @AssertThrows[HttpFileException](HttpFileBody(root, "../body", maximumBytes: 16))
        @Expect(unsafePath.code, HttpFileErrorCode.UnsafeName)
        @Expect(root.openedPaths.isEmpty())
        let tooLarge = @AssertThrows[HttpFileException](HttpFileBody(root, "body", maximumBytes: 5))
        @Expect(tooLarge.code, HttpFileErrorCode.TooLarge)
        let file = HttpFileBody(root, "body", maximumBytes: 16)
        root.files[0] = ("body", "after-change".toArray())
        let changed = @AssertThrows[IOException](file.open())
        @Expect(changed.kind == IOErrorKind.InvalidData && changed.transferred == 0)
        @Expect(root.readers.toArray().all({ stream => stream.closes.size == 1 && stream.bytesRead == 0 }))
    }

    @TestCase
    func failedFileAcquisitionDoesNotSpendTheNextReplay(): Unit {
        let root = MemoryFileRoot()
        root.put("body", [7u8])
        let file = HttpFileBody(root, "body", maximumBytes: 1)
        root.files.clear()
        file.withBody({ body =>
            let missing = @AssertThrows[HttpFileException](body.open())
            @Expect(missing.code, HttpFileErrorCode.NotFound)
            root.put("body", [7u8])
            let stream = body.open()
            let received = [0u8]
            let count = spawnScoped { stream.read(received, options: IOOptions()) }.await()
            @Expect(count == 1 && received[0] == 7u8)
        })
        @Expect(root.openedPaths.size, 3)
        @Expect(root.readers.size, 2)
        @Expect(root.readers.toArray().all({ reader => reader.closes.size == 1 }))
    }

    @TestCase
    func scopedFileReplayClosesEachAttemptAndSealsEscapedFactory(): Unit {
        let root = MemoryFileRoot()
        root.put("body", [])
        let file = HttpFileBody(root, "body", maximumBytes: 0)
        let escaped = ArrayList<Http1MessageBody>()
        let primary = IllegalStateException("application failure")
        let failure = @AssertThrows[IllegalStateException](file.withBody({ body =>
            escaped.add(body)
            let _ = body.open()
            let _ = body.open()
            @Expect(root.readers[1].isClosed() && !root.readers[2].isClosed())
            throw primary
        }))
        @Expect(refEq(failure, primary))
        let _ = @AssertThrows[IllegalStateException](escaped[0].open())
        @Expect(root.readers.size, 3)
        @Expect(root.readers.toArray().all({ stream => stream.closes.size == 1 }))
    }

    @TestCase
    func downloadStreamsThroughServerWithOneContentLength(): Unit {
        let root = MemoryFileRoot()
        let payload = Array<Byte>(9000, { index => UInt8(index % 251) })
        root.put("assets/data.bin", payload)
        let handler = HttpFileHandler(HttpFileHandlerMode.Download("assets/data.bin"), root)
        let peer = FilePeer(getHead("/assets/data.bin"))
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        let release = handler.sendResponse(server, request)

        @Expect(release == Http1Release.Reusable)
        let wire = peer.headText()
        @Expect(occurrences(wire, "Content-Length:"), 1)
        @Expect(occurrences(wire, "Content-Length: 9000"), 1)
        @Expect(occurrences(wire, "Content-Type: application/octet-stream"), 1)
        @Expect(occurrences(wire, "X-Content-Type-Options: nosniff"), 1)
        @Expect(wire.startsWith("HTTP/1.1 200 OK\r\n"))
        @Expect(wire.endsWith("\r\n\r\n"))
        let body = peer.raw()[headEndOf(wire)..]
        @Expect(body.size, payload.size)
        for (index in 0..payload.size) {
            if (body[index] != payload[index]) {
                throw IllegalStateException("download byte ${index} differs")
            }
        }
        @Expect(root.openedPaths.size, 1)
        @Expect(root.readers.size, 1)
        @Expect(root.readers[0].closes.size, 1)
        @Expect(root.readers[0].abortCalls.size, 0)
        server.close()
    }

    @TestCase
    func statusAnswersCarryOneFramingFieldAndNoBody(): Unit {
        let root = MemoryFileRoot()
        let handler = HttpFileHandler(HttpFileHandlerMode.Download("missing.bin"), root)
        let peer = FilePeer(getHead("/missing.bin"))
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        let release = handler.sendResponse(server, request)
        @Expect(release == Http1Release.Reusable)
        let wire = peer.text()
        @Expect(wire, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
        @Expect(occurrences(wire, "Content-Length:"), 1)
        server.close()
    }

    @TestCase
    func refusalBeforeAnUnconsumedBodyFinishesTheConnection(): Unit {
        let root = MemoryFileRoot()
        let handler = HttpFileHandler(HttpFileHandlerMode.Download("index.html"), root)
        let peer = FilePeer(getHead("/index.html", method: "POST", body: "x"))
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        let release = handler.sendResponse(server, request)
        @Expect(release == Http1Release.Discarded)
        let wire = peer.text()
        @Expect(wire.startsWith("HTTP/1.1 405 Method Not Allowed\r\n"))
        @Expect(occurrences(wire, "Allow: GET"), 1)
        @Expect(occurrences(wire, "Content-Length: 0"), 1)
        @Expect(occurrences(wire, "Connection: close"), 1)
        @Expect(root.openedPaths.isEmpty())
        @Expect(peer.terminations, 1)
    }

    @TestCase
    func downloadsRejectUnsafeConfiguredPaths(): Unit {
        let root = MemoryFileRoot()
        for (candidate in ["/etc/passwd", "../secret", "a/../b", "a//b", "a\\b", ""]) {
            var rejected = false
            try {
                let _ = HttpFileHandler(HttpFileHandlerMode.Download(candidate), root)
            } catch (_: HttpFileException) {
                rejected = true
            }
            @Expect(rejected)
        }
        @Expect(root.openedPaths.isEmpty())
    }

    @TestCase
    func oversizeDownloadRetiresTheOpenedReader(): Unit {
        let root = MemoryFileRoot()
        root.put("big.bin", Array<Byte>(64, repeat: 1u8))
        let handler = HttpFileHandler(HttpFileHandlerMode.Download("big.bin"), root,
            maximumBytes: 16)
        let peer = FilePeer(getHead("/big.bin"))
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        let release = handler.sendResponse(server, request)
        @Expect(release == Http1Release.Reusable)
        let wire = peer.text()
        @Expect(wire, "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\n\r\n")
        @Expect(root.readers.size, 1)
        @Expect(root.readers[0].closes.size, 1)
        server.close()
    }

    @TestCase
    func bodyWriteFailureRetiresTheReaderAndKeepsThePrimaryFailure(): Unit {
        let root = MemoryFileRoot()
        root.put("data.bin", Array<Byte>(4096, repeat: 7u8))
        let handler = HttpFileHandler(HttpFileHandlerMode.Download("data.bin"), root)
        let peer = FilePeer(getHead("/data.bin"))
        peer.failBodyWrites = true
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        var failed = false
        try {
            let _ = handler.sendResponse(server, request)
        } catch (error: IOException) {
            failed = error.kind == IOErrorKind.Faulted
        }
        @Expect(failed)
        @Expect(root.readers.size, 1)
        @Expect(root.readers[0].closes.size, 1)
    }

    @TestCase
    func multipartFramingDoesNotSpendTheFileByteAllowance(): Unit {
        for ((limit, size, status) in [(0, 0, 201), (64, 5, 201), (64, 64, 201), (64, 65, 413)]) {
            let root = MemoryFileRoot()
            let handler = HttpFileHandler(HttpFileHandlerMode.Upload, root, maximumBytes: limit,
                bufferSize: 4096, maximumParts: 4)
            let payload = Array<Byte>(size, { index => UInt8(index) })
            let body = multipartUploadBody("bnd", Some("upload.bin"), payload)
            let peer = FilePeer.binary(uploadHead("bnd", body.size), body)
            let server = peer.serve()
            try {
                let _ = handler.sendResponse(server, server.nextRequest().getOrThrow())
                @Assert(peer.text().startsWith("HTTP/1.1 ${status} "))
                if (status == 201) {
                    @Assert(root.files.size, 1)
                    @Expect(root.files[0][1], payload)
                    @Expect(root.aborted, 0)
                } else {
                    @Expect(root.files.isEmpty())
                    @Expect(root.aborted, 1)
                }
            } finally { server.close() }
        }
    }

    @TestCase
    func declaredMultipartOverflowRejectsBeforeOpeningAFile(): Unit {
        let root = MemoryFileRoot()
        let handler = HttpFileHandler(HttpFileHandlerMode.Upload, root,
            maximumBytes: 64, maximumHeaderBytes: 128, maximumParts: 1)
        let peer = FilePeer.binary(uploadHead("bnd", 64 + 128 + 4096 + 1, continueExpected: true), [],
            expectContinue: true)
        let server = peer.serve()
        try {
            let _ = handler.sendResponse(server, server.nextRequest().getOrThrow())
            @Expect(peer.text().startsWith("HTTP/1.1 413 "))
            @Expect(!peer.continueObserved && root.begunUploads.isEmpty())
        } finally { server.close() }
        let largest = Int64.Max - 128 - 4096
        let exact = HttpFileHandler(HttpFileHandlerMode.Upload, root, maximumBytes: largest,
            maximumHeaderBytes: 128, maximumParts: 1)
        @Expect(exact.maximumBytes, largest)
        let _ = @AssertThrows[IllegalArgumentException](HttpFileHandler(HttpFileHandlerMode.Upload, root,
            maximumBytes: largest + 1, maximumHeaderBytes: 128, maximumParts: 1))
    }

    @TestCase
    func uploadPublishesOneCompleteBinaryFile(): Unit {
        let root = MemoryFileRoot()
        let handler = HttpFileHandler(HttpFileHandlerMode.Upload, root)
        let payload = Array<Byte>(5000, { index => UInt8((index * 7) % 256) })
        let body = multipartUploadBody("bnd", Some("report.bin"), payload)
        let peer = FilePeer.binary(uploadHead("bnd", body.size), body)
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        let release = handler.sendResponse(server, request)
        @Expect(release == Http1Release.Reusable)
        let wire = peer.text()
        @Expect(wire, "HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n")
        @Expect(occurrences(wire, "Content-Length:"), 1)
        @Expect(root.begunUploads.size, 1)
        @Expect(root.begunUploads[0], "report.bin")
        @Expect(root.files.size, 1)
        @Expect(root.files[0][0], "report.bin")
        @Expect(root.files[0][1], payload)
        @Expect(root.aborted, 0)
        server.close()
    }

    @TestCase
    func uploadOnAnExpectingPeerGetsContinueDuringPreparation(): Unit {
        let root = MemoryFileRoot()
        let handler = HttpFileHandler(HttpFileHandlerMode.Upload, root)
        let payload = "binary".toArray()
        let body = multipartUploadBody("bnd", Some("continue.bin"), payload)
        let peer = FilePeer.binary(uploadHead("bnd", body.size, continueExpected: true), body,
            expectContinue: true)
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        let release = handler.sendResponse(server, request)
        @Expect(release == Http1Release.Reusable)
        @Expect(peer.continueObserved)
        @Expect(peer.text().startsWith("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 201 Created\r\n"))
        @Expect(root.files.size, 1)
        @Expect(root.files[0][1], payload)
        server.close()
    }

    @TestCase
    func rejectedUploadNeverPublishes(): Unit {
        let root = MemoryFileRoot()
        let handler = HttpFileHandler(HttpFileHandlerMode.Upload, root,
            filenamePolicy: { name => name.endsWith(".bin") })

        let rejectedName = multipartUploadBody("bnd", Some("run.sh"), "#!/bin/sh".toArray())
        let namePeer = FilePeer.binary(uploadHead("bnd", rejectedName.size), rejectedName)
        let nameServer = namePeer.serve()
        let nameRequest = nameServer.nextRequest().getOrThrow()
        /*
         * Closing the active part drains the rest of the multipart body, so the
         * request framing stays exact and the connection is reusable after the
         * refusal. The answer still never publishes anything.
         */
        @Expect(handler.sendResponse(nameServer, nameRequest) == Http1Release.Reusable)
        @Expect(occurrences(namePeer.text(), "Connection: close"), 0)
        @Expect(namePeer.text().startsWith("HTTP/1.1 400 Bad Request\r\n"))
        @Expect(root.files.isEmpty())
        @Expect(root.begunUploads.isEmpty())
        nameServer.close()

        let noFilename = multipartUploadBody("bnd", None, "value".toArray())
        let nonePeer = FilePeer.binary(uploadHead("bnd", noFilename.size), noFilename)
        let noneServer = nonePeer.serve()
        let noneRequest = noneServer.nextRequest().getOrThrow()
        @Expect(handler.sendResponse(noneServer, noneRequest) == Http1Release.Reusable)
        @Expect(occurrences(nonePeer.text(), "Connection: close"), 0)
        @Expect(nonePeer.text().startsWith("HTTP/1.1 400 Bad Request\r\n"))
        @Expect(root.files.isEmpty())
        noneServer.close()

        let wrongHandler = HttpFileHandler(HttpFileHandlerMode.Upload, root)
        let wrongPeer = FilePeer(getHead("/upload", method: "PUT", body: "x"))
        let wrongServer = wrongPeer.serve()
        let wrongRequest = wrongServer.nextRequest().getOrThrow()
        @Expect(wrongHandler.sendResponse(wrongServer, wrongRequest) == Http1Release.Discarded)
        let wire = wrongPeer.text()
        @Expect(wire.startsWith("HTTP/1.1 405 Method Not Allowed\r\n"))
        @Expect(occurrences(wire, "Allow: POST"), 1)
    }

    @TestCase
    func methodRefusalCannotAnswerAnotherConnectionsRequest(): Unit {
        for (mode in [HttpFileHandlerMode.Download("file.bin"), HttpFileHandlerMode.Upload]) {
            let handler = HttpFileHandler(mode, MemoryFileRoot())
            let pendingPeer = FilePeer(getHead("/pending", method: "PUT"))
            let otherPeer = FilePeer(getHead("/foreign", method: "PUT"))
            let pending = pendingPeer.serve()
            let other = otherPeer.serve()
            try {
                let request = pending.nextRequest().getOrThrow()
                let foreignRequest = other.nextRequest().getOrThrow()
                @AssertThrows[IllegalStateException](handler.sendResponse(pending, foreignRequest))
                @Expect(pendingPeer.text().isEmpty() && otherPeer.text().isEmpty())
                @Expect(handler.sendResponse(pending, request) == Http1Release.Reusable)
                @Expect(pendingPeer.text().startsWith("HTTP/1.1 405 Method Not Allowed\r\n"))
            } finally { try { pending.close() } finally { other.close() } }
        }
    }

    @TestCase
    func aStagingAbortDiagnosticCannotReplaceTheWriteRefusal(): Unit {
        let root = MemoryFileRoot()
        root.abortThrows = true
        /* The staging inode exists, then its first write fails: the abort runs. */
        root.failWrite = 0
        let handler = HttpFileHandler(HttpFileHandlerMode.Upload, root)
        let payload = Array<Byte>(64, { index => UInt8(index) })
        let body = multipartUploadBody("bnd", Some("staged.bin"), payload)
        let peer = FilePeer.binary(uploadHead("bnd", body.size), body)
        let server = peer.serve()
        let request = server.nextRequest().getOrThrow()
        let release = handler.sendResponse(server, request)

        /* The write failure is the primary outcome, not the abort's. */
        @Expect(release == Http1Release.Reusable)
        @Expect(occurrences(peer.text(), "HTTP/1.1 500 Internal Server Error\r\n"), 1)
        @Expect(root.begunUploads.size, 1)
        @Expect(root.uploads.size, 1)
        @Expect(root.uploads[0].writeCalls, 1)
        /* The stage was actually aborted before its cleanup diagnostic. */
        @Expect(root.aborted, 1)
        @Expect(root.uploads[0].wasAborted)
        @Expect(root.files.isEmpty())
        server.close()
    }

    @TestCase
    func uploadRejectsUnsafeFilenameBeforeStaging(): Unit {
        let root = MemoryFileRoot()
        let handler = HttpFileHandler(HttpFileHandlerMode.Upload, root)
        /*
          * A quoted parameter unescapes `\\` to one literal backslash, so this
          * corpus covers the wire form that actually reaches the handler.
          */
        for (name in ["../escape.bin", "dir/file.bin", "dir\\\\file.bin"]) {
            let body = multipartUploadBody("bnd", Some(name), "x".toArray())
            let peer = FilePeer.binary(uploadHead("bnd", body.size), body)
            let server = peer.serve()
            let request = server.nextRequest().getOrThrow()
            @Expect(handler.sendResponse(server, request) == Http1Release.Reusable)
            @Expect(occurrences(peer.text(), "Connection: close"), 0)
            @Expect(peer.text().startsWith("HTTP/1.1 400 Bad Request\r\n"))
            server.close()
        }
        @Expect(root.begunUploads.isEmpty())
        @Expect(root.files.isEmpty())
    }
}
