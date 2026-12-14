package oros_tls_alpn_loopback

import oros.bytes.ByteView
import oros.concurrent.spawnScoped
import oros.http.{Http1ClientRequest, Http1MessageBody, Http1Release, HttpAdaptiveClient, HttpAdaptiveResponse,
    HttpBodyOwnership, HttpMethod, HttpRetryPolicy, HttpRetrySafety}
import oros.io.{DirectMemoryStream, IOErrorKind, IOException, IOOptions, readExactDirect}
import oros.net.NetworkTimeoutPolicy
import oros.tls.{TlsErrorCode, TlsException}
import std.env.getStdOut

func verifyAdaptiveRetry(client: HttpAdaptiveClient, url: String, mode: String): Unit {
    let options = IOOptions().withTimeout(10 * Duration.second, client.clock)
    let opens = [0i64]
    let body = Http1MessageBody(Some(3), { =>
        opens[0]++
        DirectMemoryStream.fromBytes(ByteView("abc"))
    }, ownership: if (mode == "one-shot") { HttpBodyOwnership.OneShot } else { HttpBodyOwnership.Replayable })
    let request = Http1ClientRequest(HttpMethod("POST"),
        NetworkTimeoutPolicy(responseHeaders: Some(600 * Duration.millisecond)), body: Some(body))
    let retry = if (mode == "disabled") { None<HttpRetryPolicy> }
        else { Some(HttpRetryPolicy(maximumAttempts: 3, safety: HttpRetrySafety.ExplicitlySafe)) }
    let exchange = { =>
        if (mode == "idle-h1") { return retryOnIdleHttp1(client, url, request, retry, options) }
        client.request(url, request, retry: retry, options: options)
    }
    let shouldReplay = mode != "reject" && mode != "one-shot" && mode != "disabled" && mode != "head-timeout"
    if (shouldReplay) { consumePooled(exchange(), mode == "h2" || mode == "from-h1", options) }
    else if (mode == "reject") {
        let refused = try { let _ = exchange(); false } catch (error: TlsException) {
            match (error.tlsCode) {
                case TlsErrorCode.CertificateUntrusted => true
                case _ => false
            }
        }
        if (!refused) { throw IllegalStateException("replacement TLS authentication did not remain authoritative") }
    } else {
        let expected = if (mode == "head-timeout") { IOErrorKind.TimedOut } else { IOErrorKind.BrokenPipe }
        let retained = try { let _ = exchange(); false } catch (error: IOException) {
            error.kind == expected && error.transferred == 3
        }
        if (!retained) { throw IllegalStateException("ineligible attempt did not retain its precise failure") }
    }
    if (opens[0] != (if (shouldReplay) { 2 } else { 1 }) || client.observationSnapshot().streamLeases != 0) {
        throw IllegalStateException("incorrect adaptive body openings or leaked lease")
    }
    client.retire(options: options)
    println("PASS adaptive retry ${mode}")
}

private func retryOnIdleHttp1(client: HttpAdaptiveClient, url: String, request: Http1ClientRequest,
    retry: ?HttpRetryPolicy, options: IOOptions): HttpAdaptiveResponse {
    let base = url.removeSuffix("/binary?new=1")
    let original = client.request(base + "/original?old=1", Http1ClientRequest(HttpMethod("GET")), options: options)
    if (let HttpAdaptiveResponse.Http1(prior) <- original) {
        let next = spawnScoped { client.request(url, request, retry: retry, options: options) }
        try {
            let byte = [0u8]
            readExactDirect(prior.body, byte, options: options)
            if (byte != [b'!'] || !(prior.release(options: options) == Http1Release.Reusable)) {
                throw IllegalStateException("prior H1 connection could not return to the shared pool")
            }
            getStdOut().write("IDLE H1\n".toArray())
            getStdOut().flush()
            return next.await()
        } finally { prior.close() }
    }
    throw IllegalStateException("fixture did not select original H1")
}
