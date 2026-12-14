package oros_h2_loopback

import oros.http.{Http2Client, Http2PoolPolicy, Http2Stream, HttpCleartextAssembly, HttpPoolRetirementMode, HttpRoute}
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect}
import oros_linux.net.LinuxNetworkEngine

func qualifyH2Generation(net: LinuxNetworkEngine, origin: String, security: Bool, options: IOOptions): Unit {
    let pool = Http2Client(HttpRoute(HttpCleartextAssembly(net)), policy: Http2PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumWaiters: 1))
    try {
        let old = pool.openRequest(origin + "/old", "GET", endStreamOnHeaders: true, options: options)
        try {
            if (old.awaitResponse(options: options).status != 200) { throw IllegalStateException("missing old response") }
            if (security) {
                // The peer advertises one wire slot. Opening its sibling on the
                // same socket proves END_STREAM detached the first view.
                let sibling = pool.openRequest(origin + "/sibling", "GET", endStreamOnHeaders: true, options: options)
                try {
                    if (sibling.awaitResponse(options: options).status != 204 || !old.isPeerEnded || old.bufferedBytes != 3) {
                        throw IllegalStateException("the unread view did not outlive its wire slot")
                    }
                } finally { sibling.close(options: options) }
            }
            let mode = if (security) { HttpPoolRetirementMode.SecurityReplacement } else { HttpPoolRetirementMode.Graceful }
            let retired = pool.retireGeneration(mode, options: options)
            if (retired.isRetired) { throw IllegalStateException("physical receipt ignored the old view owner") }
            let denied = try {
                pool.openRequest(origin + "/forbidden", "GET", endStreamOnHeaders: true, options: options).abort()
                false
            } catch (failure: IOException) { failure.kind == IOErrorKind.Closed && failure.transferred == 0 }
            if (!denied) { throw IllegalStateException("sealed generation sent new HEADERS") }
            if (security) { requireOldBodyRevoked(old, options) }
            else { requireGracefulBody(old, options) }
            old.close(options: options)
            retired.awaitRetired(options: options)
            if (!retired.isRetired) { throw IllegalStateException("receipt returned without retirement") }
        } finally { old.close(options: options) }
    } finally { pool.close(options: options) }
}

private func requireOldBodyRevoked(old: Http2Stream, options: IOOptions): Unit {
    let target: Array<Byte> = [b'X', b'Y', b'Z']
    let refused = try { old.reader().read(target, options: options); false }
        catch (failure: IOException) { failure.kind == IOErrorKind.Closed && failure.transferred == 0 }
    if (!refused || target != [b'X', b'Y', b'Z']) { throw IllegalStateException("revocation copied detached data") }
}

private func requireGracefulBody(old: Http2Stream, options: IOOptions): Unit {
    let reader = old.reader()
    let payload = Array<Byte>(3, repeat: 0)
    readExactDirect(reader, payload, options: options)
    if (payload != [0u8, 0xffu8, b'k'] || reader.read(payload, options: options) != 0 ||
        old.trailers.getOrThrow().first("x-final") != Some("kept")) {
        throw IllegalStateException("graceful GOAWAY lost the admitted payload or trailer")
    }
}
