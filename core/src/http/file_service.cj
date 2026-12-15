/*
 * Bounded file download/upload handler for `Http1ServerConnection`.
 *
 * Adapted from Wirestack `src/http/file_handler.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros: the package is `oros.http`; Wirestack called its native
 * `http_files` shim directly, which would have made every HTTP build carry that
 * archive. Here the handler talks to an injected `HttpFileRoot`, so the HTTP
 * core stays pure and a Linux application selects the native filesystem root
 * (`oros_http_files`, a separate optional archive) or a different root — for
 * tests, an in-memory one. The handler therefore contains no FFI and no path
 * traversal logic of its own beyond the request-facing path checks; the root
 * owns descriptor confinement.
 *
 * Ownership: the handler answers through the connection, never with a bare
 * response value, because a download opens a live reader. `sendResponse`
 * reserves the exact pending request, performs the file work and the final
 * write under the connection's single exchange lease, and retires the reader
 * before leaving that lease. The connection assembles the only framing field,
 * so no status or download writes `Content-Length` itself.
 *
 * Unchanged: download requires GET and rejects absolute paths, `..` and
 * backslash components; upload requires POST, exactly one filename-bearing
 * part, a staged write that is published only after a complete body, and an
 * `application/octet-stream` download with `X-Content-Type-Options: nosniff`.
 */

package oros.http

import oros.bytes.ByteView
import oros.io.{DirectReader, DirectResource, IOOptions}

/* Stable file-handler failure categories. */
public enum HttpFileErrorCode <: Equatable<HttpFileErrorCode> {
    /* The request method is not accepted by the configured mode. */
    | MethodNotAllowed
    /* The request target or uploaded filename is not a safe root-relative name. */
    | UnsafeName
    /* The root refused the operation because the target does not exist. */
    | NotFound
    /* The root refused the operation because the target already exists. */
    | AlreadyExists
    /* The root refused the operation for permission reasons. */
    | Forbidden
    /* The declared or streamed size exceeded the configured bound. */
    | TooLarge
    /* The stored object is not a regular file. */
    | NotRegular
    /* The upload body did not contain exactly one usable file part. */
    | InvalidUpload
    /* The underlying root failed for another reason. */
    | StorageFailure

    public operator func ==(other: HttpFileErrorCode): Bool {
        match ((this, other)) {
            case (HttpFileErrorCode.MethodNotAllowed, HttpFileErrorCode.MethodNotAllowed) |
                (HttpFileErrorCode.UnsafeName, HttpFileErrorCode.UnsafeName) |
                (HttpFileErrorCode.NotFound, HttpFileErrorCode.NotFound) |
                (HttpFileErrorCode.AlreadyExists, HttpFileErrorCode.AlreadyExists) |
                (HttpFileErrorCode.Forbidden, HttpFileErrorCode.Forbidden) |
                (HttpFileErrorCode.TooLarge, HttpFileErrorCode.TooLarge) |
                (HttpFileErrorCode.NotRegular, HttpFileErrorCode.NotRegular) |
                (HttpFileErrorCode.InvalidUpload, HttpFileErrorCode.InvalidUpload) |
                (HttpFileErrorCode.StorageFailure, HttpFileErrorCode.StorageFailure) => true
            case _ => false
        }
    }
}

/* A file-handler failure that must not be converted into an HTTP status page. */
public class HttpFileException <: Exception {
    public let code: HttpFileErrorCode
    public let cause: ?Exception

    public init(code: HttpFileErrorCode, message: String, cause!: ?Exception = None<Exception>) {
        super(message)
        this.code = code
        this.cause = cause
    }

    protected override func getClassName(): String { "HttpFileException" }
}

/*
 * A file stream the handler can read and must retire. Requiring both halves
 * separates the file service from the borrowing `Http1MessageBody` contract:
 * whoever opens a file stream closes it, and a stream without a terminal
 * capability cannot be handed to the handler at all.
 */
public interface HttpFileStream <: DirectReader & DirectResource {}

/*
 * The filesystem capability a handler needs. Implementations own descriptor
 * confinement and symlink policy; nothing in `oros.http` opens a path itself.
 * Both acquisition entries take the exchange budget: an acquisition started on
 * behalf of one request must observe that request's stop and clock domain.
 */
public interface HttpFileRoot {
    /*
     * Opens a regular file beneath the root for streaming. The returned reader
     * reports the file's length through `HttpFileReader.length`.
     */
    func openRead(relativePath: String, maximumBytes: Int64, options!: IOOptions): HttpFileReader
    /* Creates a staged upload that is not visible until `commit` succeeds. */
    func beginUpload(filename: String, maximumBytes: Int64, options!: IOOptions): HttpFileUpload
}

/* One opened download stream plus its declared length. */
public class HttpFileReader {
    public let length: Int64
    public let content: HttpFileStream

    public init(content: HttpFileStream, length: Int64) {
        if (length < 0) { throw IllegalArgumentException("file length cannot be negative") }
        this.content = content
        this.length = length
    }
}

/*
 * One staged upload. `abort` must be safe after a failed or completed commit,
 * and repeated calls are no-ops; a successful commit publishes the staged
 * object and the staging is retired by `commit` itself.
 */
public interface HttpFileUpload {
    func write(bytes: ByteView, options!: IOOptions): Unit
    /* Publishes the staged file without replacing an existing one. */
    func commit(options!: IOOptions): Unit
    /* Discards the staged file; a no-op after a successful commit. */
    func abort(): Unit
}

/* What a handler does with a request. */
public enum HttpFileHandlerMode {
    /* Serves one validated root-relative path; accepts only GET. */
    | Download(String)
    /* Accepts one safe filename-bearing multipart part; accepts only POST. */
    | Upload
}

/*
 * Bounded download or upload handler. It reads no path from the wire: the
 * download mode names one validated path up front, and an upload derives its
 * destination from the part's `filename` after the shared name check.
 */
public class HttpFileHandler {
    public let mode: HttpFileHandlerMode
    public let root: HttpFileRoot
    /* File payload bytes, excluding multipart metadata and delimiters. */
    public let maximumBytes: Int64
    public let bufferSize: Int64
    private let maximumUploadBodyBytes: Int64
    public let maximumParts: Int64
    public let maximumHeaderBytes: Int64
    private let filenamePolicy: (String) -> Bool

    public init(mode: HttpFileHandlerMode, root: HttpFileRoot,
        maximumBytes!: Int64 = 1024 * 1024 * 1024,
        bufferSize!: Int64 = 64 * 1024,
        filenamePolicy!: (String) -> Bool = { _ => true },
        maximumParts!: Int64 = 128,
        maximumHeaderBytes!: Int64 = 64 * 1024) {
        if (maximumBytes < 0) { throw IllegalArgumentException("file byte bound cannot be negative") }
        if (bufferSize < 4096 || bufferSize > 1024 * 1024) {
            throw IllegalArgumentException("file buffer size must be 4096..1048576")
        }
        if (maximumParts <= 0 || maximumParts > 4096 ||
            maximumHeaderBytes <= 0 || maximumHeaderBytes > 1024 * 1024) {
            throw IllegalArgumentException("file upload multipart limits are invalid")
        }
        // The bounds above cap metadata at 2^32 bytes. Wirestack also allows
        // 4096 bytes for multipart delimiters, independently of the file cap.
        let overhead = maximumParts * maximumHeaderBytes + 4096
        maximumUploadBodyBytes = match (mode) {
            case HttpFileHandlerMode.Download(path) =>
                validateRelativePath(path)
                maximumBytes
            case HttpFileHandlerMode.Upload =>
                if (maximumBytes > Int64.Max - overhead) {
                    throw IllegalArgumentException("file upload multipart aggregate limit overflows")
                }
                maximumBytes + overhead
        }
        this.mode = mode
        this.root = root
        this.maximumBytes = maximumBytes
        this.bufferSize = bufferSize
        this.filenamePolicy = filenamePolicy
        this.maximumParts = maximumParts
        this.maximumHeaderBytes = maximumHeaderBytes
    }

    /*
     * Answers `request` on `connection` and returns how the connection may be
     * reused. The connection checks that `request` is its pending exchange,
     * so a handler cannot answer a different request than the one it inspected.
     */
    public func sendResponse(connection: Http1ServerConnection, request: Http1ServerRequest,
        options!: IOOptions = IOOptions()): Http1Release {
        match (mode) {
            case HttpFileHandlerMode.Download(path) => sendDownload(connection, request, path, options)
            case HttpFileHandlerMode.Upload => sendUpload(connection, request, options)
        }
    }

    private func sendDownload(connection: Http1ServerConnection, request: Http1ServerRequest,
        path: String, options: IOOptions): Http1Release {
        if (!isMethod(request, "GET")) {
            /*
             * The body is left unconsumed on purpose: `Http1ServerConnection`
             * then announces `Connection: close` instead of reusing a
             * connection whose request was only partly read.
             */
            return sendFileMethodRefusal(connection, request.head, "GET", options)
        }
        return connection.sendPrepared(request.head,
            { child: IOOptions =>
                /* A GET body is never needed; consume it so the connection may be reused. */
                discardBody(request.body, child)
                try {
                    let opened = root.openRead(path, maximumBytes, options: child)
                    HttpFileDownload.opened(opened, maximumBytes)
                } catch (error: HttpFileException) {
                    HttpFileDownload.refused(error.code)
                }
            },
            { prepared: HttpFileDownload => prepared.answer() },
            { prepared: HttpFileDownload => prepared.retire() },
            options: options)
    }

    private func sendUpload(connection: Http1ServerConnection, request: Http1ServerRequest,
        options: IOOptions): Http1Release {
        if (!isMethod(request, "POST")) {
            /* Unconsumed body ⇒ the connection is finished, never reused. */
            return sendFileMethodRefusal(connection, request.head, "POST", options)
        }
        return connection.sendPrepared(request.head,
            { child: IOOptions => stageUpload(request, child) },
            { answer: Http1ServerResponse => answer },
            { _: Http1ServerResponse => () },
            options: options)
    }

    /*
     * Streams the sole filename-bearing part into one staged upload and
     * publishes it only after the body ended exactly. Staging is aborted on
     * every exit that did not publish; a published upload ignores `abort`.
     */
    private func stageUpload(request: Http1ServerRequest,
        options: IOOptions): Http1ServerResponse {
        let limits = MultipartLimits(maximumParts: maximumParts,
            maximumHeaderBytes: maximumHeaderBytes, maximumHeaderCount: 32,
            maximumPartBytes: maximumBytes, maximumBodyBytes: maximumUploadBodyBytes,
            readBufferBytes: bufferSize)
        let held = UploadRetirement()
        var accepted = false
        try {
            let answer = stageUploadBody(request, limits, options, held)
            accepted = answer.status < 400
            answer
        } finally {
            let cleanup = held.retire()
            // A storage or protocol refusal has already won. A cleanup
            // diagnostic may prevent success, but cannot replace that refusal.
            if (accepted && let Some(raise) <- cleanup) { raise() }
        }
    }

    /* The upload body itself: it stages and may publish, never retires. */
    private func stageUploadBody(request: Http1ServerRequest, limits: MultipartLimits,
        options: IOOptions, held: UploadRetirement): Http1ServerResponse {
        try {
            let opened = MultipartReader.fromRequest(request, limits: limits)
            held.reader = Some(opened)
            var stagedName: ?String = None<String>
            while (true) {
                match (opened.next(options: options)) {
                    case Some(part) =>
                        try {
                            match (part.filename) {
                                case Some(filename) =>
                                    if (stagedName.isSome()) {
                                        return statusResponse(400, "Bad Request")
                                    }
                                    if (!safeUploadFilename(filename) || !filenamePolicy(filename)) {
                                        return statusResponse(400, "Bad Request")
                                    }
                                    let target = root.beginUpload(filename, maximumBytes,
                                        options: options)
                                    held.upload = Some(target)
                                    copyPart(part.body, target, options)
                                    stagedName = Some(filename)
                                case None => ()
                            }
                        } finally {
                            part.close()
                        }
                    case None => break
                }
            }
            let target = match (held.upload) {
                case Some(value) => value
                case None => return statusResponse(400, "Bad Request")
            }
            target.commit(options: options)
            held.upload = None
            statusResponse(201, "Created")
        } catch (error: MultipartException) {
            match (error.code) {
                case MultipartErrorCode.PartLimitExceeded | MultipartErrorCode.HeaderLimitExceeded |
                    MultipartErrorCode.PartBytesLimitExceeded | MultipartErrorCode.BodyBytesLimitExceeded =>
                    statusResponse(413, "Payload Too Large")
                case MultipartErrorCode.ContextStopped => throw error
                case _ => statusResponse(400, "Bad Request")
            }
        } catch (error: HttpFileException) {
            statusResponse(fileStatusOf(error.code), reasonOf(error.code))
        }
    }

    /* Streams one part into the staged upload without accumulating it. */
    private func copyPart(source: DirectReader, target: HttpFileUpload, options: IOOptions): Unit {
        let buffer = Array<Byte>(bufferSize, repeat: 0u8)
        while (true) {
            let count = source.read(buffer, options: options)
            if (count == 0) { return }
            target.write(ByteView(buffer).slice(0, count), options: options)
        }
    }

    private func discardBody(body: DirectReader, options: IOOptions): Unit {
        let buffer = Array<Byte>(bufferSize, repeat: 0u8)
        while (body.read(buffer, options: options) != 0) {}
    }
}

/* The two resources one upload answer owns, retired once and independently. */
private class UploadRetirement {
    var reader: ?MultipartReader = None<MultipartReader>
    var upload: ?HttpFileUpload = None<HttpFileUpload>

    func retire(): ?() -> Nothing {
        let staging = upload.flatMap { target => captureHttpRetirementFailure(target.abort) }
        let parser = reader.flatMap { body => captureHttpRetirementFailure(body.close) }
        if (staging.isSome()) { staging } else { parser }
    }
}

/* One opened download held for the whole exchange, with its single framing decision. */
private class HttpFileDownload {
    private let reader: ?HttpFileReader
    private let refusedCode: ?HttpFileErrorCode
    private let oversized: Bool

    private init(reader: ?HttpFileReader, refusedCode: ?HttpFileErrorCode, oversized: Bool) {
        this.reader = reader
        this.refusedCode = refusedCode
        this.oversized = oversized
    }

    static func opened(reader: HttpFileReader, maximumBytes: Int64): HttpFileDownload {
        HttpFileDownload(reader, None<HttpFileErrorCode>, reader.length > maximumBytes)
    }

    static func refused(code: HttpFileErrorCode): HttpFileDownload {
        HttpFileDownload(None<HttpFileReader>, Some(code), false)
    }

    func answer(): Http1ServerResponse {
        if (let Some(code) <- refusedCode) {
            return statusResponse(fileStatusOf(code), reasonOf(code))
        }
        if (oversized) { return statusResponse(413, "Payload Too Large") }
        let opened = reader.getOrThrow()
        let headers = HttpHeaders.builder()
            .add("Content-Type", "application/octet-stream")
            .add("X-Content-Type-Options", "nosniff")
            .build()
        /*
         * The length travels in the message body so the connection writes the
         * one `Content-Length` field. The opener only borrows the stream: this
         * object retires it, so it must never be closed by the body writer.
         */
        Http1ServerResponse(200, reason: "OK", headers: headers,
            body: Some(Http1MessageBody(Some(opened.length), { => opened.content })))
    }

    /* Retirement is not the exchange's decision: stop it, but always close. */
    func retire(): Unit {
        if (let Some(opened) <- reader) { opened.content.close(options: IOOptions()) }
    }
}

private func sendFileMethodRefusal(connection: Http1ServerConnection, request: Http1RequestHead,
    allowed: String, options: IOOptions): Http1Release {
    connection.sendPrepared(request,
        { _: IOOptions => statusResponse(405, "Method Not Allowed", allow: Some(allowed)) },
        { answer: Http1ServerResponse => answer },
        { _: Http1ServerResponse => () },
        options: options)
}

/* A root-relative path with no absolute part, `..`, backslash or control byte. */
public func validateRelativePath(value: String): Unit {
    if (!safeRelativePath(value)) {
        throw HttpFileException(HttpFileErrorCode.UnsafeName,
            "download path is not a safe relative path")
    }
}

func safeRelativePath(value: String): Bool {
    let bytes = value.toArray()
    if (bytes.isEmpty() || bytes.size > 4096 || bytes[0] == b'/' || value.contains("\\")) {
        return false
    }
    var start: Int64 = 0
    var index: Int64 = 0
    while (index <= bytes.size) {
        if (index == bytes.size || bytes[index] == b'/') {
            let length = index - start
            if (length == 0 || (length == 1 && bytes[start] == b'.') ||
                (length == 2 && bytes[start] == b'.' && bytes[start + 1] == b'.')) {
                return false
            }
            for (position in start..index) {
                let byte = bytes[position]
                if (byte < 0x20u8 || byte == 0x7Fu8) { return false }
            }
            start = index + 1
        }
        index++
    }
    true
}

/* An uploaded filename must be one safe basename. */
func safeUploadFilename(value: String): Bool {
    let bytes = value.toArray()
    if (bytes.isEmpty() || bytes.size > 1024 || value.contains("/") || value.contains("\\")) {
        return false
    }
    safeRelativePath(value) && !value.contains("/")
}

private func isMethod(request: Http1ServerRequest, expected: String): Bool {
    request.head.method.value == expected
}

/*
 * A status-only answer. It declares no framing at all: the connection derives
 * `Content-Length: 0` from the absent body, so the field exists exactly once.
 */
private func statusResponse(status: UInt16, reason: String,
    allow!: ?String = None<String>): Http1ServerResponse {
    let builder = HttpHeaders.builder()
    if (let Some(value) <- allow) { let _ = builder.add("Allow", value) }
    Http1ServerResponse(status, reason: reason, headers: builder.build())
}

private func fileStatusOf(code: HttpFileErrorCode): UInt16 {
    match (code) {
        case HttpFileErrorCode.NotFound => 404
        case HttpFileErrorCode.AlreadyExists => 409
        case HttpFileErrorCode.Forbidden => 403
        case HttpFileErrorCode.TooLarge => 413
        case HttpFileErrorCode.UnsafeName | HttpFileErrorCode.NotRegular |
            HttpFileErrorCode.InvalidUpload => 400
        case HttpFileErrorCode.MethodNotAllowed => 405
        case HttpFileErrorCode.StorageFailure => 500
    }
}

private func reasonOf(code: HttpFileErrorCode): String {
    match (code) {
        case HttpFileErrorCode.NotFound => "Not Found"
        case HttpFileErrorCode.AlreadyExists => "Conflict"
        case HttpFileErrorCode.Forbidden => "Forbidden"
        case HttpFileErrorCode.TooLarge => "Payload Too Large"
        case HttpFileErrorCode.MethodNotAllowed => "Method Not Allowed"
        case HttpFileErrorCode.StorageFailure => "Internal Server Error"
        case _ => "Bad Request"
    }
}
