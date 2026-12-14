package oros_h2_loopback

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1MessageBody, Http2Client, Http2PoolPolicy, HttpBodyOwnership,
    HttpConnectionAssembly, HttpDuplex, HttpMethod, HttpOrigin, HttpRetryPolicy, HttpRoute}
import oros.io.{DirectMemoryStream, DirectWriter, IOErrorKind, IOException, IOOptions, writeAllDirect}
import oros.time.Clock
import std.sync.{AtomicInt64, Monitor}

// The real TCP writer sends stream 3 HEADERS before this fixture withholds its
// receipt. The sibling response is the reader's proof that GOAWAY was handled.
class HeadReceiptBoundary {
    private let gate = Monitor()
    private var released = false

    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }

    func awaitRelease(options: IOOptions, clock: Clock): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                while (!released) { options.checkActive(clock); gate.wait() }
            }
        })
    }
}

private class HeadReceiptWriter <: DirectWriter {
    private let writer: DirectWriter
    private let barrier: HeadReceiptBoundary
    private let deadline: IOOptions

    init(writer: DirectWriter, barrier: HeadReceiptBoundary, deadline: IOOptions) {
        this.writer = writer
        this.barrier = barrier
        this.deadline = deadline
    }

    public prop clock: Clock { get() { writer.clock } }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        if (source.size < 9 || source[3] != 1 || source[5] != 0 || source[6] != 0 || source[7] != 0 || source[8] != 3) {
            return writer.write(source, options: options)
        }
        writeAllDirect(writer, source, options: options)
        barrier.awaitRelease(deadline, clock)
        source.size
    }
}

private class HeadReceiptAssembly <: HttpConnectionAssembly {
    private let inner: HttpConnectionAssembly
    private let barrier: HeadReceiptBoundary
    private let deadline: IOOptions

    init(inner: HttpConnectionAssembly, barrier: HeadReceiptBoundary, deadline: IOOptions) {
        this.inner = inner
        this.barrier = barrier
        this.deadline = deadline
    }

    public prop clock: Clock { get() { inner.clock } }

    public func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex {
        let raw = inner.assemble(origin, options: options)
        HttpDuplex(raw.reader, HeadReceiptWriter(raw.writer, barrier, deadline), raw.resource)
    }
}

func qualifyH2BeforeUpload(clear: HttpConnectionAssembly, origin: String, replay: Bool, options: IOOptions): Unit {
    let barrier = HeadReceiptBoundary()
    let pool = Http2Client(HttpRoute(HeadReceiptAssembly(clear, barrier, options)), policy:
        Http2PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 2))
    try {
        let sibling = pool.openRequest(origin + "/sibling", "GET", endStreamOnHeaders: true, options: options)
        let opens = AtomicInt64(0)
        let body = Http1MessageBody(Some(4), { =>
            opens.fetchAdd(1)
            DirectMemoryStream.fromBytes(ByteView("data"))
        }, ownership: HttpBodyOwnership.Replayable)
        let request = Http1ClientRequest(HttpMethod("PUT"), body: Some(body))
        let policy = if (replay) { Some(HttpRetryPolicy(maximumAttempts: 2)) } else { None<HttpRetryPolicy> }
        let outcome = spawnScoped { =>
            try {
                requireRetryBody(pool.request(origin + "/retry", request, options: options, retry: policy), "ok", options)
                replay
            } catch (error: IOException) {
                !replay && error.kind == IOErrorKind.BrokenPipe && error.transferred == 0
            }
        }
        try {
            requireRetryBody(sibling, "old", options)
        } finally { barrier.release() }
        if (!outcome.await() || opens.load() != (if (replay) { 1 } else { 0 }) ||
            pool.observationSnapshot().streamLeases != 0) {
            throw IllegalStateException("the excluded stream opened a producer or leaked an admission")
        }
    } finally { barrier.release(); pool.close() }
}
