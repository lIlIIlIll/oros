/* Adapted from Wirestack src/http/body.cj at d496a242 (Apache-2.0).
 * Oros uses the selected file root and explicitly scopes borrowed attempts. */
package oros.http

import oros.io.{DirectLimitedReader, DirectReader, IOErrorKind, IOException, IOOptions}
import oros.time.Clock

/** Replayable regular file under a borrowed root. Construction opens and closes
 * the file for its length, without reading its contents. The caller must keep
 * the root open and the file stable: length equality is not content identity.
 * Use inside spawnScoped; acquisition, reads and close may wait for I/O. */
public class HttpFileBody {
    private let root: HttpFileRoot
    private let path: String
    private let maximum: Int64
    public let length: Int64

    /** A negative bound is invalid. Unsafe paths and oversized files raise
     * HttpFileException. Acquisition uses the caller's I/O budget. */
    public init(root: HttpFileRoot, path: String, maximumBytes!: Int64, options!: IOOptions = IOOptions()) {
        if (maximumBytes < 0) { throw IllegalArgumentException("Negative HTTP file body bound") }
        validateRelativePath(path)
        let file = openBoundedFile(root, path, maximumBytes, options)
        file.content.close(options: IOOptions())
        this.root = root
        this.path = path
        maximum = maximumBytes
        length = file.length
    }

    /** Returns an independent, caller-owned stream capped at the declared
     * length. A changed length within the bound raises InvalidData(0). */
    public func open(options!: IOOptions = IOOptions()): HttpFileStream {
        let file = openBoundedFile(root, path, maximum, options)
        var transferred = false
        try {
            if (file.length != length) { throw IOException(IOErrorKind.InvalidData, "File length changed") }
            let stream = HttpFileBodyStream(file.content, length)
            transferred = true
            stream
        } finally {
            // Preserve the original refusal or allocation failure.
            if (!transferred) { let _ = captureHttpRetirementFailure({ => file.content.close(options: IOOptions()) }) }
        }
    }

    /** Synchronous, sequential borrowing only. Each attempt opens with the
     * supplied acquisition budget, after retiring its predecessor. Neither
     * the descriptor nor its readers may escape the callback. */
    public func withBody(use: (Http1MessageBody) -> Unit, options!: IOOptions = IOOptions()): Unit {
        let attempts = FileBodyAttempts(this, options)
        var completed = false
        try {
            use(Http1MessageBody(Some(length), attempts.next, ownership: HttpBodyOwnership.Replayable))
            completed = true
        } finally {
            let cleanup = captureHttpRetirementFailure(attempts.finish)
            if (completed && let Some(raise) <- cleanup) { raise() }
        }
    }
}

private func openBoundedFile(root: HttpFileRoot, path: String, maximum: Int64, options: IOOptions): HttpFileReader {
    let file = root.openRead(path, maximum, options: options)
    if (file.length <= maximum) { return file }
    let _ = captureHttpRetirementFailure({ => file.content.close(options: IOOptions()) })
    throw HttpFileException(HttpFileErrorCode.TooLarge, "File exceeds bound")
}

private class FileBodyAttempts {
    private let file: HttpFileBody
    private let options: IOOptions
    private var active: ?HttpFileStream = None
    private var sealed = false

    init(file: HttpFileBody, options: IOOptions) { this.file = file; this.options = options }

    func next(): DirectReader {
        if (sealed) { throw IllegalStateException("HTTP file replay is no longer active") }
        sealed = true
        closeActive()
        // A failed acquisition transferred nothing. The next explicit
        // attempt may retry; a failure to retire the previous stream may not.
        try {
            let stream = file.open(options: options)
            active = Some(stream)
            stream
        } finally { sealed = false }
    }

    func finish(): Unit { sealed = true; closeActive() }

    private func closeActive(): Unit {
        if (let Some(stream) <- active) {
            active = None
            stream.close(options: IOOptions())
        }
    }
}

private class HttpFileBodyStream <: HttpFileStream {
    private let file: HttpFileStream
    private let reader: DirectLimitedReader<HttpFileStream>

    init(file: HttpFileStream, length: Int64) {
        this.file = file
        reader = DirectLimitedReader<HttpFileStream>(file, length)
    }

    public prop clock: Clock { get() { reader.clock } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.checkClock(clock)
        if (file.isClosed()) { throw IOException(IOErrorKind.Closed, 0) }
        reader.read(destination, options: options)
    }
    public func close(options!: IOOptions): Unit { file.close(options: options) }
    public func abort(): Unit { file.abort() }
    public func isClosed(): Bool { file.isClosed() }
}
