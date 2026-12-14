package oros_h2_loopback

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http2Client, Http2OutboundLimits, Http2PoolPolicy, Http2WriteQueueFullException,
    HttpConnectionAssembly, HttpDuplex, HttpOrigin, HttpRoute}
import oros.io.{DirectWriter, IOOptions, writeAllDirect}
import oros.time.Clock
import std.env.{getStdIn, getStdOut}

private class OutboundPrefixPause <: DirectWriter {
    OutboundPrefixPause(let wire: DirectWriter, let prefix: HeadReceiptBoundary,
        let release: HeadReceiptBoundary, let deadline: IOOptions) {}

    public prop clock: Clock { get() { wire.clock } }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        if (source.size != 12 || source[3] != 0u8) { return wire.write(source, options: options) }
        writeAllDirect(wire, source.slice(0, 10), options: options)
        prefix.release()
        release.awaitRelease(deadline, clock)
        10
    }
}

private class HoldOriginOutbound <: HttpConnectionAssembly {
    HoldOriginOutbound(let inner: HttpConnectionAssembly, let held: HttpOrigin, let deadline: IOOptions) {}
    let prefix = HeadReceiptBoundary()
    let release = HeadReceiptBoundary()

    public prop clock: Clock { get() { inner.clock } }

    public func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex {
        let raw = inner.assemble(origin, options: options)
        if (!origin.sameOrigin(held)) { return raw }
        HttpDuplex(raw.reader, OutboundPrefixPause(raw.writer, prefix, release, deadline), raw.resource)
    }
}

func qualifySharedOutbound(clear: HttpConnectionAssembly, leftOrigin: String, rightOrigin: String,
    options: IOOptions): Unit {
    let gate = HoldOriginOutbound(clear, HttpOrigin.parse(leftOrigin), options)
    let limits = Http2OutboundLimits(dataBytes: 12u64, dataBytesPerOwner: 12u64, ordinaryControlBytes: 512u64)
    let pool = Http2Client(HttpRoute(gate), policy: Http2PoolPolicy(maximumConnections: 2,
        maximumConnectionsPerOrigin: 2, outboundLimits: limits))
    try {
        let left = pool.openRequest(leftOrigin + "/held", "PUT", options: options)
        let right = pool.openRequest(rightOrigin + "/independent", "PUT", options: options)
        let write = spawnScoped { left.output().write(ByteView("abc"), options: options) }
        try {
            gate.prefix.awaitRelease(options, pool.clock)
            try {
                let _ = right.output().write(ByteView("bad"), options: options)
                throw IllegalStateException("the second connection bypassed the shared DATA cap")
            } catch (_: Http2WriteQueueFullException) { () }
            getStdOut().write("H2 OTHER REFUSED\n".toArray())
            getStdOut().flush()
            let permit = [0u8]
            if (getStdIn().read(permit) != 1 || permit[0] != b'1') {
                throw IllegalStateException("the peer did not observe the original partial frame")
            }
        } finally { gate.release.release() }
        if (write.await() != 3 || right.output().write(ByteView("xyz"), options: options) != 3) {
            throw IllegalStateException("settlement did not restore the complete DATA capacity")
        }
        left.endLocalStream(options: options)
        right.endLocalStream(options: options)
        requireRetryBody(left, "left", options)
        requireRetryBody(right, "right", options)
    } finally { gate.release.release(); pool.close() }
}
