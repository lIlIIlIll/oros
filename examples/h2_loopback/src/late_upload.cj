package oros_h2_loopback

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1MessageBody, Http2Client, Http2PoolPolicy, HttpBodyOwnership,
    HttpConnectionAssembly, HttpMethod, HttpRetryPolicy, HttpRoute}
import oros.io.{DirectMemoryStream, DirectReader, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.sync.AtomicInt64
import std.env.getStdOut

private class LateUploadReader <: DirectReader {
    private let time: Clock
    private let deadline: IOOptions
    private let mode: String
    private var first = true
    let stopped = HeadReceiptBoundary()
    let releaseRead = HeadReceiptBoundary()

    init(clock: Clock, deadline: IOOptions, mode: String) {
        time = clock
        this.deadline = deadline
        this.mode = mode
    }

    public prop clock: Clock { get() { time } }

    public func read(target: Array<Byte>, options!: IOOptions): Int64 {
        if (first) {
            first = false
            target[0] = b'a'
            target[1] = b'b'
            return 2
        }
        options.withStopNotifications(clock, stopped.release, { =>
            getStdOut().write("H2 BORROW ARMED\n".toArray())
            getStdOut().flush()
            releaseRead.awaitRelease(deadline, clock)
            target[0] = b'c'
            target[1] = b'd'
            if (mode == "cancelled") { throw IOException(IOErrorKind.Cancelled, 2, nativeStatus: 56) }
            if (mode == "eof") { 0 } else { 2 }
        })
    }
}

func qualifyH2LateUpload(clear: HttpConnectionAssembly, origin: String, mode: String, options: IOOptions): Unit {
    let pool = Http2Client(HttpRoute(clear), policy:
        Http2PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 2))
    let original = LateUploadReader(pool.clock, options, mode)
    try {
        let sibling = pool.openRequest(origin + "/sibling", "GET", endStreamOnHeaders: true, options: options)
        let opens = AtomicInt64(0)
        let body = Http1MessageBody(Some(4), { =>
            if (opens.fetchAdd(1) == 0) { original } else { DirectMemoryStream.fromBytes(ByteView("abcd")) }
        }, ownership: HttpBodyOwnership.Replayable)
        let request = Http1ClientRequest(HttpMethod("PUT"), body: Some(body))
        let replay = mode != "cancelled" && mode != "exhausted"
        let policy = HttpRetryPolicy(maximumAttempts: if (mode == "exhausted") { 1 } else { 2 })
        let outcome = spawnScoped { =>
            try {
                requireRetryBody(pool.request(origin + "/retry", request, options: options, retry: Some(policy)),
                    "ok", options)
                replay
            } catch (error: IOException) {
                let expected = if (mode == "cancelled") { IOErrorKind.Cancelled } else { IOErrorKind.BrokenPipe }
                !replay && error.kind == expected && error.transferred == 2 &&
                    (mode != "cancelled" || (error.causes.size == 1 && (error.causes[0] as IOException).getOrThrow().nativeStatus == 56))
            }
        }
        try {
            requireRetryBody(sibling, "old", options)
            original.stopped.awaitRelease(options, pool.clock)
        } finally { original.releaseRead.release() }
        if (!outcome.await() || opens.load() != (if (replay) { 2 } else { 1 }) ||
            pool.observationSnapshot().streamLeases != 0) {
            throw IllegalStateException("the retired upload or producer result had the wrong outcome")
        }
    } finally { original.releaseRead.release(); pool.close() }
}
