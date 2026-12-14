package oros_h2_loopback

import oros.bytes.ByteView
import oros.http.{Http1ClientRequest, Http1MessageBody, Http2Client, Http2PoolPolicy, Http2Stream, HttpBodyOwnership,
    HttpCleartextAssembly, HttpMethod, HttpRetryPolicy, HttpRetrySafety, HttpRoute}
import oros.io.{DirectMemoryStream, IOErrorKind, IOException, IOOptions}
import oros.net.{DnsClient, DnsClientConfig, DnsError, DnsResolveReason, NetworkErrorCode, NetworkIOException, Resolver}
import oros.time.{Clock, MonotonicInstant}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxDnsTransactionIds, LinuxNetworkEngine}
import std.convert.Parsable
import std.net.IPSocketAddress

private class StrictOpeningResolver <: Resolver {
    private let time: Clock
    private let source: UInt16
    private let accepting: UInt16
    private let due: MonotonicInstant
    private let dns: ?DnsClient
    var calls = 0

    init(time: Clock, source: UInt16, accepting: UInt16, due: MonotonicInstant, dns: ?DnsClient) {
        this.time = time
        this.source = source
        this.accepting = accepting
        this.due = due
        this.dns = dns
    }
    public prop clock: Clock { get() { time } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        options.checkActive(clock)
        if (host != "attempt.example.test" || options.deadline != Some(due) || port != accepting) {
            throw IllegalStateException("H2 re-entry changed the authority or root deadline")
        }
        calls++
        if (let Some(client) <- dns) { return client.resolve(host, port, options: options) }
        [IPSocketAddress("127.0.0.1", if (calls == 1) { source } else { accepting })]
    }
}

private func strictOpeningFailure(mode: String, attempt: () -> Http2Stream): Unit {
    let refused = try { let _ = attempt(); false }
        catch (error: NetworkIOException) {
            if (let NetworkErrorCode.ConnectRefused <- error.code) { error.nativeStatus == 111 } else { false }
        } catch (error: DnsError) {
            if (let DnsResolveReason.TemporaryFailure <- error.reason) { mode == "dns-disabled" } else { false }
        } catch (error: IOException) {
            mode == "tcp-goaway-exhausted" && error.kind == IOErrorKind.BrokenPipe && error.transferred == 4
        }
    if (!refused) { throw IllegalStateException("opening failure lost its exact native/phase classification") }
}

private func checkStrictOpening(net: LinuxNetworkEngine, resolver: StrictOpeningResolver,
    port: UInt16, mode: String, options: IOOptions): Unit {
    let client = Http2Client(HttpRoute(HttpCleartextAssembly(net, resolver: Some(resolver))), policy:
        Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1))
    let opens = [0i64]
    let body = Http1MessageBody(Some(4), { => opens[0]++; DirectMemoryStream.fromBytes(ByteView("data")) },
        ownership: if (mode == "one-shot") { HttpBodyOwnership.OneShot } else { HttpBodyOwnership.Replayable })
    let request = Http1ClientRequest(HttpMethod(if (mode == "post" || mode == "one-shot") { "POST" } else { "PUT" }),
        body: Some(body))
    let safety = if (mode == "one-shot") { HttpRetrySafety.ExplicitlySafe } else { HttpRetrySafety.IdempotentMethods }
    let tries: Int64 = if (mode == "one-attempt") { 1 } else if (mode == "tcp-goaway-replayed") { 3 } else { 2 }
    let retry = if (mode.endsWith("disabled")) { None<HttpRetryPolicy> }
        else { Some(HttpRetryPolicy(maximumAttempts: tries, safety: safety)) }
    let success = mode == "dns" || mode == "tcp" || mode == "tcp-goaway-replayed"
    try {
        let attempt = { => client.request("http://attempt.example.test:${port}/retry", request,
            options: options, retry: retry) }
        if (success) { requireRetryBody(attempt(), "ok", options) } else { strictOpeningFailure(mode, attempt) }
        let observed = client.observationSnapshot()
        let expectedCalls = if (tries == 3) { 3 } else if (success || mode == "tcp-goaway-exhausted") { 2 } else { 1 }
        let expectedOpens = if (tries == 3) { 2 } else if (expectedCalls == 2) { 1 } else { 0 }
        if (resolver.calls != expectedCalls || opens[0] != expectedOpens ||
            observed.streamLeases != 0 || observed.connecting != 0 || observed.quarantined != 0) {
            throw IllegalStateException("incorrect probe count, premature body opening or leaked admission")
        }
    } finally { client.close() }
}

func qualifyH2Opening(source: String, target: String, mode: String): Int64 {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let first = UInt16.parse(source)
            let port = UInt16.parse(target)
            let due = net.clock.now() + 8 * Duration.second
            let dns = if (mode.startsWith("dns")) {
                let config = DnsClientConfig(nameservers: [IPSocketAddress("127.0.0.1", first)], attempts: 1,
                    maximumMessageBytes: 512)
                Some(DnsClient(config: config, udp: { address => net.bindDatagram(address) }, tcp: net,
                    ids: LinuxDnsTransactionIds(), clock: net.clock))
            } else { None<DnsClient> }
            try { checkStrictOpening(net, StrictOpeningResolver(net.clock, first, port, due, dns), port, mode,
                IOOptions(deadline: Some(due))) }
            finally { if (let Some(client) <- dns) { client.close() } }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS h2c opening-${mode}")
    0
}
