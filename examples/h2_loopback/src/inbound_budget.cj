package oros_h2_loopback

import oros.http.{Http2Client, Http2ManagedDataLimits, Http2OutboundLimits, Http2PoolPolicy, Http2StreamEnding,
    HttpCleartextAssembly, HttpRoute}
import oros.io.{IOException, IOOptions}

func qualifySharedInbound(assembly: HttpCleartextAssembly, first: String, second: String, options: IOOptions): Unit {
    let limits = Http2ManagedDataLimits(receiveBytes: 7u64, bytesPerRoute: 20u64, bytesPerOrigin: 20u64)
    let policy = Http2PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 1,
        outboundLimits: Http2OutboundLimits(managedData: Some(limits)))
    let client = Http2Client(HttpRoute(assembly), policy: policy)
    try {
        let held = client.openRequest("${first}/held", "GET", endStreamOnHeaders: true, options: options)
        try {
            let part = [0u8]
            if (held.awaitResponse(options: options).status != 200 || held.reader().read(part, options: options) != 1 ||
                part[0] != b'a' || !held.isPeerEnded || held.bufferedBytes != 2) {
                throw IllegalStateException("expected original detached body to retain its unread prefix")
            }
            expectInboundReset(client, "${second}/denied", options)
            expectInboundReset(client, "${second}/bad-length", options)
            let healthy = client.openRequest("${second}/control", "GET", endStreamOnHeaders: true, options: options)
            try { requireBody(healthy, 204, [], options) } finally { healthy.close() }
            requireBody(held, 200, [b'b', b'c'], options)
        } finally { held.close() }
        let recovered = client.openRequest("${second}/recovered", "GET", endStreamOnHeaders: true, options: options)
        try { requireBody(recovered, 200, [b'o', b'k'], options) } finally { recovered.close() }
    } finally { client.close(options: options) }
}

private func expectInboundReset(client: Http2Client, url: String, options: IOOptions): Unit {
    let stream = client.openRequest(url, "GET", endStreamOnHeaders: true, options: options)
    try {
        if (stream.awaitResponse(options: options).status != 200) { throw IllegalStateException("expected a final head") }
        try { let _ = stream.reader().read([0u8], options: options) }
        catch (_: IOException) {
            if (let Some(Http2StreamEnding.Reset(_)) <- stream.endpoint && stream.bufferedBytes == 0) { return }
            throw IllegalStateException("incorrect DATA rejection outcome")
        }
        throw IllegalStateException("denied DATA was delivered")
    } finally { stream.close() }
}
